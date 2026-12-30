# frozen_string_literal: true

require "timeout"

module CloseoutVerifications
  # Admits immutable merge-bound verification work for the main scheduler.
  # @spec STAGED-CLOSEOUT-ADOPTION-009 STAGED-CLOSEOUT-ADOPTION-010
  class Admit
    HOSTED_DISCOVERY_TIMEOUT = 30
    IDENTITY_INDEX = "index_agent_runs_closeout_verification_attempt_identity".freeze

    Outcome = Data.define(:runs, :reason) do
      def admitted? = runs.any?
    end

    def self.call(...) = new(...).call

    def initialize(source_pr:, merge_commit_sha:, mapping_ids: nil)
      @source_pr = source_pr
      @merge_commit_sha = merge_commit_sha.to_s
      @mapping_ids = mapping_ids
    end

    def call
      return Outcome.new([], "source_lineage_missing") unless source_pr&.is_pull_request? && source_issue
      return Outcome.new([], "merge_revision_missing") if merge_commit_sha.blank?
      return Outcome.new([], "project_inactive") unless Project.active.where(id: project.id).exists?
      return Outcome.new([], "project_paused") if paused?

      mapping_results = merged_revision_mappings.filter_map do |mapping|
        eligible(mapping) unless hosted_generation_unavailable?(mapping)
      end
      return Outcome.new([], @existing_reason || no_mapping_reason(mapping_results)) if mapping_results.empty?
      return Outcome.new([], no_mapping_reason(mapping_results)) if mapping_results.none?(&:eligible?)

      runs = mapping_results.filter_map { |result| admit(result.mapping) if result.eligible? }
      Outcome.new(runs, runs.empty? ? (@existing_reason || "already_current_result") : nil)
    end

    private

    attr_reader :mapping_ids, :merge_commit_sha, :source_pr

    def project = source_pr.project

    def source_issue
      @source_issue ||= source_pr.parent_issue || source_evidence_run&.issue
    end

    def source_evidence_run
      @source_evidence_run ||= PartialCloseouts::Assessment.latest_source_pull_request_evidence_run_for(
        project:, pull_request_number: source_pr.github_number
      )
    end

    def paused?
      project.paused? || project.scheduler_paused? || project.quality_paused? || project.account.scheduler_paused?
    end

    # @spec STAGED-CLOSEOUT-ADOPTION-015
    def merged_revision_mappings
      mappings = project.staged_closeout_mappings.where(issue: source_issue).approved.where(stage: "merged_revision").includes(:policy_amendments)
      mappings = mappings.where(id: mapping_ids) unless mapping_ids.nil?
      mappings.order(:id)
    end

    def eligible(mapping)
      StagedCloseoutAdoption::Mappings.eligible_for(mapping:, project:, issue: source_issue, observed_merge: true)
    end

    # This read cannot authorize a generation. Available work still traverses
    # current mapping/target validation and the admission-time retry check.
    # @spec HOSTED-CI-EVIDENCE-002
    def hosted_generation_unavailable?(mapping)
      return false unless mapping.execution_path == "hosted_ci"

      existing = identity_scope(mapping).order(closeout_verification_generation: :desc).first
      retry_state = RetryPolicy.for(mapping:, run: existing)
      return false if retry_state.generation

      scope = StagedCloseoutAdoption::Mappings.eligible_scope_for(mapping:, project:, issue: source_issue, observed_merge: true)
      unless scope.eligible?
        @existing_reason = scope.reason
        return true
      end

      ProcessRunQueueJob.perform_later if existing&.status == "queued"
      @existing_reason = retry_reason(retry_state)
      true
    end

    def no_mapping_reason(results)
      if results.empty?
        return "live_target_unconfirmed" if live_environment_mapping?

        return "no_merged_revision_mapping"
      end

      results.map(&:reason).compact.first || "no_eligible_mapping"
    end

    def live_environment_mapping?
      project.staged_closeout_mappings.where(issue: source_issue).approved.where(stage: "live_environment").exists?
    end

    def admit(mapping)
      history = identity_scope(mapping).order(:closeout_verification_generation).to_a
      existing = existing_run(mapping, history:)
      retry_state = RetryPolicy.for(mapping:, run: existing, history:)
      recovery_check = repair_check(existing) if retry_state.reason == "failure_repair_required" &&
        mapping.execution_path == "technical_prerequisite"
      retry_state = RetryPolicy.for(mapping:, run: existing, history:, repair_ready: true) if recovery_check
      unless retry_state.generation
        @existing_reason = retry_reason(retry_state)
        return
      end

      if mapping.execution_path == "hosted_ci"
        @hosted_targets ||= {}
        @hosted_targets[mapping.id] = discover_hosted_target(mapping)
        return unless @hosted_targets[mapping.id]
      end

      persist_admission(mapping, retry_state.generation, recovery_check:)
    rescue ActiveRecord::RecordNotUnique => error
      raise error unless identity_collision?(error)

      @existing_reason ||= "already_admitted"
      nil
    end

    def retry_reason(state)
      case state.reason
      when "verification_in_progress" then "already_admitted"
      when "result_current" then "already_current_result"
      else state.reason
      end
    end

    # Discovery precedes the admission transaction. A pending provider job is
    # observed again by the existing merge sweep without spending a generation.
    # @spec HOSTED-CI-EVIDENCE-001 HOSTED-CI-EVIDENCE-002 HOSTED-CI-EVIDENCE-003 HOSTED-CI-EVIDENCE-006
    def discover_hosted_target(mapping)
      return hosted_unavailable("hosted_collector_host_unavailable") unless hosted_collector_host

      Timeout.timeout(HOSTED_DISCOVERY_TIMEOUT) do
        client = project.client
        context = client.pull_request_ci_context(project.full_name, source_pr.github_number)
        unless context.is_a?(Hash) && context[:merged] == true && context[:merge_sha] == merge_commit_sha &&
            context[:head].is_a?(String) && context[:head].match?(/\A[0-9a-f]{40}\z/) &&
            context[:base_ref].is_a?(String) && context[:base_ref].match?(%r{\A[A-Za-z0-9][A-Za-z0-9_./-]{0,254}\z})
          return hosted_unavailable("hosted_source_identity_mismatch")
        end
        rows = client.full_verification_runs(project.full_name, sha: context.fetch(:head),
          branch: context.fetch(:base_ref), event: "pull_request")
        unless rows.is_a?(Array) && rows.size <= GithubClient::WORKFLOW_RUNS_PER_PAGE && rows.all? do |row|
          row.is_a?(Hash) && row[:id].is_a?(Integer) && row[:id].positive? &&
            row[:run_attempt].is_a?(Integer) && row[:run_attempt].positive? &&
            row[:head_sha] == context.fetch(:head) && row[:event] == "pull_request"
        end
          return hosted_unavailable("hosted_workflow_identity_unavailable")
        end
        return hosted_unavailable("hosted_workflow_identity_unavailable") unless rows.map { |row| row[:id] }.uniq.size == rows.size

        selected = rows.select { |row| row[:path] == mapping.target_key }.max_by { |row| row[:id] }
        return hosted_unavailable("hosted_workflow_missing") unless selected
        return hosted_unavailable("hosted_workflow_waiting") unless selected[:status] == "completed"
        return hosted_unavailable("hosted_workflow_identity_unavailable") unless selected[:conclusion].is_a?(String) && selected[:conclusion].present?

        { "run_id" => selected.fetch(:id), "attempt" => selected.fetch(:run_attempt),
          "expected_head_sha" => context.fetch(:head), "base_ref" => context.fetch(:base_ref) }
      end
    rescue GithubClient::AuthenticationError
      hosted_unavailable("hosted_authentication_unavailable")
    rescue GithubClient::RateLimitError
      hosted_unavailable("hosted_rate_limited")
    rescue GithubClient::Error
      hosted_unavailable("hosted_provider_unavailable")
    rescue Timeout::Error
      hosted_unavailable("hosted_discovery_timeout")
    end

    def hosted_collector_host
      return @hosted_collector_host if defined?(@hosted_collector_host)

      registry = Containers.host_registry
      default = registry.host(registry.default_host)
      hosts = registry.hosts.select { |host| host.backend.is_a?(Containers::Backends::LocalDocker) }
      selected = if default&.backend.is_a?(Containers::Backends::LocalDocker)
        default
      elsif hosts.one?
        hosts.first
      end
      @hosted_collector_host = selected&.identifier
    end

    def hosted_unavailable(reason)
      @existing_reason ||= reason
      nil
    end

    # The run row and its GoodJob row commit together: an enqueue failure
    # rolls the admission back instead of stranding a queued identity that
    # every later observation would refuse to re-enqueue.
    def persist_admission(mapping, generation, recovery_check: nil)
      AgentRun.transaction do
        attributes = run_attributes(mapping).merge(closeout_verification_generation: generation)
        if recovery_check
          attributes[:external_metadata] = attributes.fetch(:external_metadata).merge("closeout_recovery" => recovery_check)
        end
        run = AgentRun.create!(attributes)
        ProcessRunQueueJob.perform_later
        run
      end
    end

    # Uses the same rollout/placement inspection as execution. This is a
    # prerequisite recheck, never a capacity reservation or new authorization.
    def repair_check(run)
      inspection = TechnicalPrerequisites::CapabilityInspection.call(agent_run: run,
        performance_recipe: run.external_metadata.dig(TechnicalPrerequisites::RECIPE_KEY, "performance_measurement"))
      return unless inspection.runnable?

      { "from_run_id" => run.id, "checked_at" => Time.current.utc.iso8601(6),
        "capability" => "runnable", "host" => inspection.host }
    end

    # Only the admission identity's unique index converges to the winning
    # admission; a violation of any other constraint is a bug and surfaces.
    def identity_collision?(error)
      error.message.include?(IDENTITY_INDEX)
    end

    def existing_run(mapping, history: nil)
      run = history&.last || identity_scope(mapping).order(closeout_verification_generation: :desc).first
      return unless run

      ProcessRunQueueJob.perform_later if run.status == "queued"
      @existing_reason = run.status == "completed" ? "already_current_result" : "already_admitted"
      run
    end

    def identity_scope(mapping)
      AgentRun.where(project:, issue: source_issue, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL,
        source_pull_request_number: source_pr.github_number, base_commit_sha: merge_commit_sha,
        closeout_mapping_id: mapping.id)
    end

    def run_attributes(mapping)
      attributes = {
        project:, issue: source_issue, agent_type: "internal_agent", goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL,
        status: "queued", trigger_type: "automatic", synthetic: true,
        branch_name: "closeout-verification-#{SecureRandom.hex(6)}",
        source_pull_request_number: source_pr.github_number, base_commit_sha: merge_commit_sha,
        closeout_mapping_id: mapping.id, closeout_criterion_key: mapping.criterion_key,
        closeout_recipe_version: mapping.target_version, closeout_recipe_digest: mapping.target_digest,
        external_metadata: { "closeout_verification" => {
          "stage" => mapping.stage, "mapping_revision" => mapping.revision,
          "source_pr_number" => source_pr.github_number, "merged_commit_sha" => merge_commit_sha
        } }
      }
      if mapping.execution_path == "hosted_ci"
        request = @hosted_targets.fetch(mapping.id)
        attributes[:expected_remote_head_sha] = request.fetch("expected_head_sha")
        attributes[:closeout_environment] = "github_actions"
        attributes[:external_metadata]["container_host_selection"] = {
          "explicit_host" => hosted_collector_host, "fallback" => "disabled", "source" => "hosted_ci_collector"
        }
        attributes[:external_metadata].fetch("closeout_verification")["hosted_ci"] = request
      end
      attributes
    end
  end
end
