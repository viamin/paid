# frozen_string_literal: true

require "json"
require "digest"
require "timeout"
require_relative "hosted_ci_artifact"
require_relative "hosted_ci_contract"
require_relative "../../../scripts/lib/rspec_impact/results"

module CloseoutVerifications
  # Structural hosted evidence only. Admission and semantic acceptance remain
  # with their existing owners; this reader never mutates an issue or assessment.
  class CollectHostedCi
    IMPLEMENTATION_SHA256 = Digest::SHA256.file(__FILE__).hexdigest.freeze
    Result = Data.define(:outcome, :reason, :evidence)
    class InvalidProof < StandardError
      attr_reader :outcome

      def initialize(outcome, reason)
        @outcome = outcome
        super(reason)
      end
    end
    PROVIDER_STATUSES = %w[queued in_progress completed waiting requested pending].freeze
    PROVIDER_CONCLUSIONS = %w[success failure neutral cancelled skipped timed_out action_required startup_failure stale].freeze
    ARTIFACT_NAMES = [ "rspec-impact-plan", *5.times.map { |index| "rspec-shard-#{index}" } ].freeze
    JOB_STEPS = { "test" => "Verify test execution", **5.times.to_h { |index| [ "test-shard (#{index})", "Run tests" ] } }.freeze
    CONTEXT_KEYS = %w[event_name candidate_sha pr_head_sha base_sha policy_sha base_ref pr_number run_id attempt].sort.freeze

    def self.call(...) = new(...).call

    def initialize(client:, repository:, target:, run_id:, attempt:, expected_head_sha:, source_pr_number:, deadline:, expected_base_ref: "main")
      @client, @repository, @target = client, repository, target
      @run_id, @attempt, @expected_head_sha = run_id, attempt, expected_head_sha
      @source_pr_number, @deadline = source_pr_number, deadline
      @expected_base_ref = expected_base_ref
      @evidence = { "kind" => "hosted_ci", "environment" => "github_actions", "provider_outcome" => "unknown",
        "coverage_outcome" => "unverified", "summary" => {}, "jobs" => [], "artifacts" => [] }
    end

    # @spec HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-004 HOSTED-CI-EVIDENCE-005 HOSTED-CI-EVIDENCE-006
    def call
      capture_outcome do
        validate_request!
        Timeout.timeout(deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) do
          validate_run!
          reject!("waiting", "workflow_not_completed") unless @run["status"] == "completed"
          result = capture_outcome(handle_timeout: false) do
            validate_jobs!
            validate_artifacts!
            verify_reports!
            outcome = provider_terminal_outcome || (@jobs_successful ? "passed" : "partial")
            Result.new(outcome, outcome == "passed" ? nil : (@coverage_reason || "workflow_not_successful"), evidence)
          end
          evidence["collection_reason"] = result.reason if result.reason
          # Partial observations need the same final freshness check as success.
          reject!("stale", "reviewed_contract_changed") unless proof_implementation_digest == @implementation_digest
          validate_run!
          reject!("waiting", "workflow_not_completed") unless @run["status"] == "completed"
          result
        end
      end
    end

    # @spec HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-004 HOSTED-CI-EVIDENCE-006
    def capture_outcome(handle_timeout: true)
      yield
    rescue InvalidProof => error
      failed_observation(error.outcome, error.message, evidence)
    rescue HostedCiArtifact::Error => error
      outcome = case error.message
      when "artifact_entries_missing" then "missing"
      when "artifact_entries_duplicate" then "partial"
      else "unavailable"
      end
      failed_observation(outcome, error.message, evidence)
    rescue HostedCiContract::Error => error
      failed_observation("unavailable", error.message, evidence)
    rescue Paid::RspecImpact::Unavailable => error
      failed_observation("partial", error.message, evidence)
    rescue GithubClient::AuthenticationError
      failed_observation("unavailable", "provider_authentication_unavailable", evidence)
    rescue GithubClient::RateLimitError
      failed_observation("unavailable", "provider_rate_limited", evidence)
    rescue GithubClient::RedirectNotApprovedError => error
      failed_observation("unavailable", "#{error.resource}_redirect_not_approved", evidence)
    rescue GithubClient::Error
      failed_observation("unavailable", "provider_unavailable", evidence)
    rescue Timeout::Error
      raise unless handle_timeout

      failed_observation("unavailable", "collection_deadline_exceeded", evidence)
    rescue JSON::ParserError, KeyError
      failed_observation("unavailable", "evidence_malformed", evidence)
    end

    private

    attr_reader :client, :repository, :target, :run_id, :attempt, :expected_head_sha, :source_pr_number, :deadline, :evidence, :expected_base_ref

    def failed_observation(outcome, reason, observations)
      if observations["coverage_outcome"] == "complete"
        observations["historical_summary"] = observations.delete("summary")
        observations["summary"] = {}
        observations["coverage_outcome"] = "unverified"
      end
      Result.new(outcome, reason, observations)
    end

    def reject!(outcome, reason) = raise(InvalidProof.new(outcome, reason))

    def validate_request!
      unless deadline.is_a?(Numeric) && deadline.finite? && deadline > Process.clock_gettime(Process::CLOCK_MONOTONIC)
        reject!("unavailable", "collection_deadline_exceeded")
      end
      unless [ run_id, attempt, source_pr_number ].all? { |value| value.is_a?(Integer) && value.positive? } &&
          expected_head_sha.is_a?(String) && expected_head_sha.match?(/\A[0-9a-f]{40}\z/) && target.is_a?(Hash) &&
          expected_base_ref.is_a?(String) && expected_base_ref.bytesize.between?(1, 255)
        reject!("wrong_identity", "collection_identity_invalid")
      end
      match = /\A#{Regexp.escape(HostedCiContract::PROFILE)}:([1-9]\d{0,18}):([0-9a-f]{40})\z/.match(target.fetch(:version))
      reject!("wrong_identity", "reviewed_contract_invalid") unless match

      @workflow_id, @definition_sha = match[1].to_i, match[2]
      @implementation_digest = proof_implementation_digest
      current = HostedCiContract.build(repository:, workflow_path: target.fetch(:key), workflow_id: @workflow_id,
        definition_sha: @definition_sha, implementation_digest: @implementation_digest)
      reject!("stale", "reviewed_contract_changed") unless current == target
      evidence["workflow"] = { "repository" => repository, "path" => target.fetch(:key), "workflow_id" => @workflow_id,
        "run_id" => run_id, "attempt" => attempt, "expected_head_sha" => expected_head_sha, "profile" => HostedCiContract::PROFILE }
    end

    def record(value)
      reject!("unavailable", "provider_shape_invalid") unless value.is_a?(Hash) || value.is_a?(Sawyer::Resource)

      JSON.parse(JSON.generate(value.to_h))
    end

    def validate_run!
      @run = record(client.actions_run(repository, run_id, fresh: true))
      repo = @run["repository"]
      unless repo.is_a?(Hash) && repo["full_name"].is_a?(String) && repo["full_name"].casecmp?(repository) &&
          repo["id"].is_a?(Integer) && repo["id"].positive? && @run["id"] == run_id && @run["workflow_id"] == @workflow_id &&
          @run["path"] == target.fetch(:key) && @run["head_sha"] == expected_head_sha && %w[pull_request push].include?(@run["event"])
        reject!("wrong_identity", "provider_run_identity_mismatch")
      end
      reject!("stale", "provider_attempt_changed") unless @run["run_attempt"] == attempt

      reject!("unavailable", "provider_run_state_invalid") unless valid_provider_state?(@run)

      @repository_id = repo.fetch("id")
      evidence["provider_outcome"] = @run["conclusion"] || @run["status"]
      definition = client.workflow_definition(repository, path: target.fetch(:key), ref: expected_head_sha)
      unless definition == { workflow_id: @workflow_id, path: target.fetch(:key), definition_sha: @definition_sha, source_sha: expected_head_sha }
        reject!("stale", "workflow_definition_changed")
      end
    end

    def valid_provider_state?(record)
      return false unless PROVIDER_STATUSES.include?(record["status"])

      conclusion = record["conclusion"]
      conclusion.nil? ? record["status"] != "completed" : PROVIDER_CONCLUSIONS.include?(conclusion)
    end

    def validate_jobs!
      jobs = client.workflow_attempt_jobs(repository, run_id:, attempt:)
      unless jobs.is_a?(Array) && jobs.size <= 100 && jobs.all? { |job| job.is_a?(Hash) }
        reject!("unavailable", "provider_jobs_incomplete")
      end
      jobs = jobs.map { |job| record(job) }
      unless jobs.all? { |job| job["id"].is_a?(Integer) && job["id"].positive? && job["run_id"] == run_id && job["head_sha"] == expected_head_sha } &&
          jobs.map { |job| job["id"] }.uniq.size == jobs.size
        reject!("wrong_identity", "provider_job_identity_mismatch")
      end
      unless jobs.all? { |job| job["name"].is_a?(String) && job["name"].bytesize.between?(1, 250) && valid_provider_state?(job) }
        reject!("unavailable", "provider_job_state_invalid")
      end
      evidence["jobs"] = jobs.map { |job| job.slice("id", "name", "status", "conclusion") }
      @jobs_successful = true
      JOB_STEPS.each do |name, step_name|
        selected = jobs.select { |job| job["name"] == name }
        unless selected.one? && selected.first["status"] == "completed" && selected.first["conclusion"] == "success"
          mark_partial_jobs!("required_jobs_not_successful")
          next
        end
        steps = selected.first["steps"]
        unless steps.is_a?(Array) && steps.size <= 1_000 && steps.all? { |step| step.is_a?(Hash) }
          mark_partial_jobs!("required_test_step_not_executed")
          next
        end
        steps = steps.select { |step| step["name"] == step_name }
        unless steps.one? && steps.first["status"] == "completed" && steps.first["conclusion"] == "success"
          mark_partial_jobs!("required_test_step_not_executed")
        end
      end
    end

    def mark_partial_jobs!(reason)
      @jobs_successful = false
      @coverage_reason ||= reason
      evidence["coverage_outcome"] = "partial"
    end

    def provider_terminal_outcome
      case @run["conclusion"]
      when "success" then nil
      when "cancelled" then "cancelled"
      when "skipped", "neutral" then "partial"
      else "failed"
      end
    end

    def validate_artifacts!
      rows = client.workflow_run_artifacts(repository, run_id:)
      reject!("unavailable", "provider_artifacts_incomplete") unless rows.is_a?(Array) && rows.size <= 100
      rows = rows.map { |row| record(row) }
      @artifacts = ARTIFACT_NAMES.to_h do |name|
        selected = rows.select { |row| row["name"] == name }
        reject!("missing", "required_artifact_missing") if selected.empty?
        reject!("partial", "required_artifact_duplicate") unless selected.one?

        artifact = selected.first
        unless artifact["id"].is_a?(Integer) && artifact["id"].positive? && artifact["workflow_run"].is_a?(Hash) &&
            artifact["workflow_run"].values_at("id", "head_sha", "repository_id") == [ run_id, expected_head_sha, @repository_id ]
          reject!("wrong_identity", "artifact_identity_mismatch")
        end
        unless artifact["expired"] == false && artifact["digest"].is_a?(String) && artifact["digest"].match?(/\Asha256:[0-9a-f]{64}\z/) &&
            artifact["size_in_bytes"].is_a?(Integer) && artifact["size_in_bytes"].between?(1, HostedCiArtifact::MAX_ARCHIVE_BYTES)
          reject!("unavailable", "artifact_unavailable")
        end
        [ name, artifact ]
      end
      reject!("wrong_identity", "artifact_identity_mismatch") unless @artifacts.values.map { |row| row.fetch("id") }.uniq.size == ARTIFACT_NAMES.size

      evidence["artifacts"] = @artifacts.values.map { |row| row.slice("id", "name", "digest", "size_in_bytes") }
    end

    def archive_entries(name, paths)
      artifact = @artifacts.fetch(name)
      bytes = client.workflow_artifact_archive(repository, artifact_id: artifact.fetch("id"), deadline:)
      HostedCiArtifact.read(bytes:, expected_digest: artifact.fetch("digest").delete_prefix("sha256:"), entries: paths, deadline:)
    end

    def verify_reports!
      plan_bytes = archive_entries("rspec-impact-plan", [ "rspec-impact-plan.json" ]).fetch("rspec-impact-plan.json")
      plan = JSON.parse(plan_bytes)
      reject!("partial", "full_execution_scope_missing") unless plan.is_a?(Hash) && plan["execution_scope"] == "full"

      context = plan.fetch("context")
      validate_context!(context)
      inventory, partitions = candidate_inventory(context)
      reject!("partial", "candidate_inventory_mismatch") unless plan["spec_files"] == inventory.keys.sort

      reports = {}
      receipts = 5.times.map do |index|
        paths = [ "tmp/rspec-impact-execution-#{index}.json", "tmp/rspec-shard-#{index}.json" ]
        files = archive_entries("rspec-shard-#{index}", paths)
        receipt = JSON.parse(files.fetch(paths.first))
        reject!("unavailable", "receipt_malformed") unless receipt.is_a?(Hash) && receipt["context"].is_a?(Hash)
        reject!("stale", "receipt_attempt_mismatch") unless receipt["context"]["attempt"] == attempt.to_s
        reports[index] = files.fetch(paths.last)
        receipt
      end
      arguments = { partitions:, context:, receipts:, reports:, expected_scope: "full", digest: Digest::SHA256.hexdigest(plan_bytes),
        zero_example_files: Paid::RspecImpact::ZERO_EXAMPLE_SPEC_FILES }
      if @jobs_successful
        begin
          summary = Paid::RspecImpact.verify_execution_evidence(**arguments, process_success: true)
        rescue Paid::RspecImpact::Unavailable
          capture_report_observations(arguments)
          raise
        end
      else
        capture_report_observations(arguments)
      end
      evidence.merge!("coverage_outcome" => "complete", "summary" => summary) if @jobs_successful
    end

    def capture_report_observations(arguments)
      evidence["report_observations"] = Paid::RspecImpact.observe_execution_evidence(**arguments)
    rescue Paid::RspecImpact::Unavailable
      # Invalid report identity or structure grants no report observation.
      nil
    end

    def proof_implementation_digest
      HostedCiContract.implementation_digest(client:, collector_digest: self.class::IMPLEMENTATION_SHA256)
    end

    def validate_context!(context)
      unless context.is_a?(Hash) && context.keys.sort == CONTEXT_KEYS
        reject!("wrong_identity", "candidate_context_mismatch")
      end
      if context["attempt"].is_a?(String) && context["attempt"].match?(/\A[1-9]\d{0,19}\z/) && context["attempt"] != attempt.to_s
        reject!("stale", "artifact_attempt_mismatch")
      end
      unless context["run_id"] == run_id.to_s && context["attempt"] == attempt.to_s &&
          context["event_name"] == @run["event"] && context["candidate_sha"].is_a?(String) && context["candidate_sha"].match?(/\A[0-9a-f]{40}\z/)
        reject!("wrong_identity", "candidate_context_mismatch")
      end
      if @run["event"] == "pull_request"
        unless context["pr_head_sha"] == expected_head_sha && context["pr_number"] == source_pr_number.to_s &&
            context["base_ref"] == expected_base_ref && context["base_sha"].is_a?(String) &&
            context["base_sha"].match?(/\A[0-9a-f]{40}\z/) && context["policy_sha"] == context["base_sha"]
          reject!("wrong_identity", "candidate_context_mismatch")
        end
      elsif context["candidate_sha"] != expected_head_sha ||
          !context.values_at("pr_head_sha", "base_sha", "policy_sha", "base_ref", "pr_number").all? { |value| value.nil? || value == "" }
        reject!("wrong_identity", "candidate_context_mismatch")
      end
    end

    def candidate_inventory(context)
      candidate = context.fetch("candidate_sha")
      commit = record(client.commit(repository, candidate))
      tree_sha = commit["commit"].is_a?(Hash) && commit["commit"]["tree"].is_a?(Hash) ? commit["commit"]["tree"]["sha"] : nil
      unless commit["sha"] == candidate && tree_sha.is_a?(String) && tree_sha.match?(/\A[0-9a-f]{40}\z/)
        reject!("wrong_identity", "candidate_commit_mismatch")
      end
      if @run["event"] == "pull_request"
        parents = commit["parents"]
        unless parents.is_a?(Array) && parents.all? { |parent| parent.is_a?(Hash) } &&
            parents.map { |parent| parent["sha"] } == [ context.fetch("base_sha"), expected_head_sha ]
          reject!("wrong_identity", "candidate_parents_mismatch")
        end
      end
      tree = record(client.tree(repository, candidate, recursive: true))
      unless tree["truncated"] == false && tree["sha"] == tree_sha &&
          tree["tree"].is_a?(Array) && tree["tree"].size <= 100_000 && tree["tree"].all? { |entry| entry.is_a?(Hash) && entry["path"].is_a?(String) }
        reject!("unavailable", "candidate_inventory_unavailable")
      end
      rows = tree["tree"].select { |entry| Paid::RspecShards.eligible?(entry.fetch("path")) }
      unless !rows.empty? && rows.all? { |entry| entry["type"] == "blob" && %w[100644 100755].include?(entry["mode"]) &&
          entry["size"].is_a?(Integer) && entry["size"] >= 0 } && rows.map { |entry| entry["path"] }.uniq.size == rows.size
        reject!("partial", "candidate_inventory_invalid")
      end
      inventory = rows.to_h { |entry| [ entry.fetch("path"), entry.fetch("size") ] }
      [ inventory, Paid::RspecShards.partition_inventory(inventory:, count: 5) ]
    rescue ArgumentError
      reject!("partial", "candidate_inventory_invalid")
    end
  end
end
