# frozen_string_literal: true

require "timeout"

module ConflictRepairs
  # Produces one new, immutable decision from an automatically-produced repair artifact.
  # It performs no coding and never rewrites the producer's history.
  # @spec AUTO-MERGE-011 AUTO-MERGE-017
  class ReassessScope
    SCOPE_RECOVERY_PROTOCOL = 3
    TIMEOUT = 45
    PUBLICATION_RESERVE_SECONDS = 5
    TREE_ENTRY_MODES = { "100644" => "blob", "100755" => "blob", "120000" => "blob",
      "040000" => "tree", "160000" => "commit" }.freeze
    private_constant :TREE_ENTRY_MODES
    # Adapter rescues of StandardError must not renew the enclosing deadline.
    class DeadlineExceeded < Exception; end
    RequestingActorUnauthorized = Class.new(StandardError)

    Result = Data.define(:status, :evidence, :reason) do
      def accepted? = status == :accepted
    end

    def self.call(...) = new(...).call

    def self.reassessable_producer?(agent_run)
      return false unless agent_run.automatic? && agent_run.focus == "merge_conflict" && agent_run.result_commit_sha.present?

      agent_run.status == "failed" || (agent_run.status == "timeout" && completed_timeout_artifact?(agent_run))
    end

    def self.completed_timeout_artifact?(agent_run)
      assessment = agent_run.external_metadata["conflict_repair_scope_assessment"]
      return false unless assessment.is_a?(Hash) && assessment["base_sha"].present? &&
        assessment["base_sha"] == agent_run.external_metadata["pre_run_head_sha"] &&
        assessment["head_sha"] == agent_run.result_commit_sha && assessment["integration_base_sha"].present? &&
        assessment["status"].in?(%w[approved rejected unavailable])

      coding, push, completion = %w[run_agent push_branch complete_existing_pr_run].map do |key|
        agent_run.agent_run_phases.where(phase_key: key).reorder(started_at: :desc, id: :desc).first
      end
      return false unless coding && push && completion

      coding.status == "completed" && push.status == "completed" &&
        completion.status == "failed" && completion.metadata.is_a?(Hash) &&
        completion.metadata["scope_assessment_status"] == assessment["status"] &&
        push.started_at >= coding.finished_at && completion.started_at >= push.finished_at
    end
    private_class_method :completed_timeout_artifact?

    def initialize(agent_run:, requested_by: nil, deadline: nil)
      @agent_run = agent_run
      @requested_by = requested_by
      @deadline = deadline || monotonic_now + TIMEOUT
      @publication_reserve = [ PUBLICATION_RESERVE_SECONDS, TIMEOUT / 4.0 ].min
    end

    def call
      with_phase("assessment") { reassess }
    rescue DeadlineExceeded
      deadline_failure
    rescue RequestingActorUnauthorized
      refused("requesting_actor_not_authorized")
    end

    private

    def reassess
      with_phase("eligibility") do
        return refused("producer_is_not_an_immutable_failed_repair") unless eligible?
        return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?
        return refused("project_or_issue_paused") if paused?
        return refused("source_issue_untrusted") unless issue.trusted?
        return refused("cost_budget_exhausted") unless CostBudgets::Check.call(project, agent_run:)[:allowed]
        return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?
      end

      refs = with_phase("provider_metadata") { current_refs }
      @provider_refs = refs
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?
      return unavailable("Current provider refs are unavailable", agent_run.result_commit_sha) unless refs
      return unavailable("Provider head no longer matches the immutable artifact", refs[:head], refs[:base]) unless refs[:head] == agent_run.result_commit_sha

      existing = ConflictRepairScopeEvidence.current_for(agent_run:, head_sha: refs[:head], integration_base_sha: refs[:base])
      return Result.new(:accepted, existing, nil) if existing && existing.status != "unavailable"

      assess(refs)
    rescue GithubClient::Error => error
      with_phase("publication") { unavailable_after_provider_failure(error) }
    end

    attr_reader :agent_run, :requested_by

    def project = @project ||= agent_run.project.reload
    def issue = @issue ||= agent_run.issue&.reload
    def eligible? = self.class.reassessable_producer?(agent_run) && pre_run_sha.present? && issue.present?
    def paused? = project.paused? || project.scheduler_paused? || project.quality_paused? || project.account.scheduler_paused? || issue.paused?
    def pre_run_sha = agent_run.external_metadata["pre_run_head_sha"]

    def current_refs
      refs = project.client.pull_request_ref_oids(project.full_name, agent_run.source_pull_request_number)
      refs if refs.is_a?(Hash) && refs.values_at(:base, :head).all? { |sha| sha.is_a?(String) && sha.present? }
    end

    def assess(refs)
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?

      base = with_phase("base_comparison") { project.client.compare_summary(project.full_name, pre_run_sha, refs[:base]) }
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?

      result = with_phase("result_comparison") { project.client.compare_summary(project.full_name, pre_run_sha, refs[:head]) }
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?

      base = project_base_comparison(base, result, refs[:base])

      decision = with_phase("semantic") do
        AssessScope.call(agent_run:, base_comparison: base, result_comparison: result,
          timeout: work_seconds_remaining, deadline: @deadline - @publication_reserve)
      end
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?

      # A second provider read closes both range races. Do not publish a
      # decision for a range that is no longer the provider's current base/HEAD.
      current = with_phase("provider_recheck") { current_refs }
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?
      return unavailable("Current provider refs are unavailable", agent_run.result_commit_sha) unless current

      unless current[:head] == refs[:head] && current[:base] == refs[:base]
        return Result.new(:accepted, record("unavailable", "Provider base or head changed during scope reassessment", nil, nil, current[:head], current[:base]), nil)
      end

      Result.new(:accepted, record(decision.status, decision.explanation, decision.base_imported_paths, decision.repair_authored_paths, current[:head], refs[:base]), decision.failure_category)
    end

    # @spec AUTO-MERGE-013
    def project_base_comparison(base, result, integration_base)
      base_files = Array(base[:files] || base["files"])
      result_files = Array(result[:files] || result["files"])
      limit = AssessScope::MAX_COMPARE_FILES
      return base unless base_files.size >= limit && result_files.size < limit
      original = agent_run.external_metadata["conflict_repair_scope_assessment"]
      return base if original.is_a?(Hash) && %w[approved rejected].include?(original["status"])

      paths = result_files.map { |file| file[:filename] || file["filename"] }
      unless paths.uniq.size == paths.size && paths.all? { |path| scope_path?(path) }
        raise GithubClient::IncompleteTreeError, "Scope result paths are malformed"
      end
      return base.merge(files: []) if paths.empty?

      import_base = original_import_base(integration_base)
      before = with_phase("base_projection") { scope_tree(pre_run_sha) }
      raise RequestingActorUnauthorized unless requesting_actor_authorized?

      after = with_phase("base_projection") { scope_tree(import_base) }
      raise RequestingActorUnauthorized unless requesting_actor_authorized?

      patches = import_base == integration_base ? base_files.index_by { |file| file[:filename] || file["filename"] } : {}
      files = paths.filter_map do |path|
        previous = before[path]
        current = after[path]
        next if previous == current

        status = if previous.nil?
          "added"
        elsif current.nil?
          "removed"
        else
          "modified"
        end
        (patches[path] || {}).symbolize_keys.merge(filename: path, sha: (current || previous).fetch(:sha), status: status)
      end
      return base.merge(files: files) if import_base == integration_base

      { files: files, base_import_ref: import_base, integration_base_ref: integration_base }
    end

    def original_import_base(integration_base)
      original = agent_run.external_metadata["conflict_repair_scope_assessment"]
      return integration_base unless original.is_a?(Hash) && original["integration_base_sha"].present?

      origin = original["integration_base_sha"]
      unless original["status"] == "unavailable" && original["base_sha"] == pre_run_sha &&
          original["head_sha"] == agent_run.result_commit_sha &&
          [ origin, integration_base, pre_run_sha, agent_run.result_commit_sha ].all? { |ref| ref.to_s.match?(/\A[0-9a-f]{40}\z/i) }
        raise GithubClient::IncompleteTreeError, "Original scope range does not match the artifact"
      end
      return integration_base if origin == integration_base

      [ integration_base, agent_run.result_commit_sha ].each do |target|
        proof = with_phase("base_provenance") do
          raise RequestingActorUnauthorized unless requesting_actor_authorized?

          project.client.compare(project.full_name, origin, target)
        end
        raise RequestingActorUnauthorized unless requesting_actor_authorized?

        metadata = proof.respond_to?(:to_h) && !proof.is_a?(Array) ? proof.to_h.symbolize_keys : nil
        ancestor = metadata&.[](:merge_base_commit)
        ancestor = ancestor.to_h.symbolize_keys if ancestor.respond_to?(:to_h) && !ancestor.is_a?(Array)
        unless metadata && %w[ahead identical].include?(metadata[:status]) && ancestor.is_a?(Hash) && ancestor[:sha] == origin
          raise GithubClient::IncompleteTreeError, "Original import base ancestry is unverified"
        end
      end
      origin
    end

    def scope_tree(ref)
      raise GithubClient::IncompleteTreeError, "Scope tree ref is not immutable" unless ref.to_s.match?(/\A[0-9a-f]{40}\z/i)
      raise RequestingActorUnauthorized unless requesting_actor_authorized?

      response = project.client.tree(project.full_name, ref, recursive: true)
      unless response.respond_to?(:to_h) && !response.is_a?(Array)
        raise GithubClient::IncompleteTreeError, "Scope tree response is malformed"
      end
      response = response.to_h.symbolize_keys
      rows = response[:tree]
      unless response[:truncated] == false && rows.is_a?(Array) && rows.size <= 100_000
        raise GithubClient::IncompleteTreeError, "Scope tree inventory is incomplete"
      end

      rows.each_with_object({}) do |row, entries|
        entry = row.respond_to?(:to_h) && !row.is_a?(Array) ? row.to_h.symbolize_keys : nil
        path = entry&.[](:path)
        unless entry && scope_path?(path) && !entries.key?(path) &&
            entry[:sha].is_a?(String) && entry[:sha].match?(/\A[0-9a-f]{40}\z/i) &&
            TREE_ENTRY_MODES[entry[:mode]] == entry[:type] && entry[:type].present?
          raise GithubClient::IncompleteTreeError, "Scope tree entry is malformed"
        end
        entries[path] = entry.slice(:sha, :mode, :type)
      end
    end

    def scope_path?(path)
      path.is_a?(String) && path.present? && !path.match?(ScopeEvidence::UNTRUSTWORTHY_PATH_PATTERN) &&
        path.split("/", -1).none? { |part| part.empty? || part == "." || part == ".." }
    end

    def unavailable(message, provider_head, base_sha = nil)
      Result.new(:accepted, record("unavailable", message, [], [], provider_head, base_sha), nil)
    end

    def unavailable_after_provider_failure(error)
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?

      evidence = record("unavailable", "Provider comparison evidence was unavailable (#{error.class.name})", nil, nil, agent_run.result_commit_sha)
      Result.new(:accepted, evidence, provider_failure_category(error))
    rescue RequestingActorUnauthorized
      refused("requesting_actor_not_authorized")
    end

    # @spec AUTO-MERGE-015
    def provider_failure_category(error)
      case error
      when GithubClient::AuthenticationError then "authentication_failure"
      when GithubClient::NotFoundError then "provider_not_found"
      when GithubClient::IncompleteTreeError then "deterministic_incomplete"
      when GithubClient::RateLimitError then "transient_provider"
      when GithubClient::ApiError then api_failure_category(error)
      else "deterministic_provider"
      end
    end

    def api_failure_category(error)
      if error.status.nil? && (error.cause.is_a?(Faraday::TimeoutError) || error.cause.is_a?(Faraday::ConnectionFailed) || error.cause.is_a?(Faraday::SSLError))
        return "transient_transport"
      end

      status = error.status.to_i
      return "transient_provider" if [ 408, 429 ].include?(status) || (500..599).cover?(status)

      "provider_request_rejected"
    end

    def record(status, explanation, base_paths, repair_paths, provider_head, base_sha = nil)
      with_phase("publication") do
        attributes = { agent_run:, account: project.account, project:, issue:, requested_by:, pre_run_sha:,
          integration_base_sha: base_sha || "unavailable", result_sha: agent_run.result_commit_sha,
          provider_head_sha: provider_head, status:, explanation:, base_imported_paths: base_paths || [], repair_authored_paths: repair_paths || [] }
        ActiveRecord::Base.transaction do
          locked_requester = lock_requester_authorization!
          raise RequestingActorUnauthorized unless AgentRunPolicy.new(locked_requester, agent_run).retry?

          ConflictRepairScopeEvidence.create_or_find_by!(attributes.slice(:agent_run, :pre_run_sha, :integration_base_sha, :result_sha, :provider_head_sha, :status)) do |evidence|
            evidence.assign_attributes(attributes)
          end
        end
      end
    end

    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    def work_seconds_remaining = @deadline - monotonic_now - @publication_reserve

    def with_phase(phase)
      started = monotonic_now
      expired = false
      budget = %w[assessment publication].include?(phase) ? @deadline - started : work_seconds_remaining
      raise DeadlineExceeded unless budget.positive?

      Timeout.timeout(budget, DeadlineExceeded) { yield }
    rescue DeadlineExceeded
      expired = true
      @expired_phase ||= phase
      raise
    ensure
      Rails.logger.info(message: "conflict_repairs.scope_phase", agent_run_id: agent_run.id,
        phase:, elapsed_ms: ((monotonic_now - started) * 1000).round,
        remaining_ms: [ ((@deadline - monotonic_now) * 1000).round, 0 ].max,
        deadline_exhausted: expired)
    end

    def deadline_failure
      phase = @expired_phase || "assessment"
      message = "Scope reassessment deadline exhausted (phase: #{phase})"
      raise AgentHarness::TimeoutError, message if @expired_phase == "publication" || monotonic_now >= @deadline

      evidence = record("unavailable", message, [], [],
        @provider_refs&.dig(:head) || agent_run.result_commit_sha, @provider_refs&.dig(:base))
      Result.new(:accepted, evidence, "transient_harness_timeout")
    rescue DeadlineExceeded
      raise AgentHarness::TimeoutError, "Scope reassessment publication deadline exhausted (phase: #{phase})"
    rescue RequestingActorUnauthorized
      refused("requesting_actor_not_authorized")
    end

    # Lock every row that can grant or revoke +retry?+ before checking it and
    # publishing immutable evidence. A concurrent revocation consequently
    # commits before this decision (which refuses) or after its publication.
    def lock_requester_authorization!
      requester = User.lock.find_by(id: requested_by&.id)
      raise RequestingActorUnauthorized unless requester

      AccountMembership.lock.where(user: requester, account: project.account).load
      ProjectMembership.lock.where(user: requester, project:).load
      requester.reload
    end

    def requesting_actor_authorized?
      return false unless requested_by

      AgentRunPolicy.new(requested_by.reload, agent_run).retry?
    rescue ActiveRecord::RecordNotFound
      false
    end

    def refused(reason) = Result.new(:refused, nil, reason)
  end
end
