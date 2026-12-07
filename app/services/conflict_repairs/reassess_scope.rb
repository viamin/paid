# frozen_string_literal: true

module ConflictRepairs
  # Produces one new, immutable decision from an automatically-produced repair artifact.
  # It performs no coding and never rewrites the producer's history.
  # @spec AUTO-MERGE-011
  class ReassessScope
    SCOPE_RECOVERY_PROTOCOL = 2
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

    def initialize(agent_run:, requested_by: nil)
      @agent_run = agent_run
      @requested_by = requested_by
    end

    def call
      return refused("producer_is_not_an_immutable_failed_repair") unless eligible?
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?
      return refused("project_or_issue_paused") if paused?
      return refused("source_issue_untrusted") unless issue.trusted?
      return refused("cost_budget_exhausted") unless CostBudgets::Check.call(project, agent_run:)[:allowed]
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?

      pr = project.client.pull_request(project.full_name, agent_run.source_pull_request_number)
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?
      return unavailable("Provider head no longer matches the immutable artifact", pr.head.sha) unless pr.head.sha == agent_run.result_commit_sha

      existing = ConflictRepairScopeEvidence.current_for(agent_run:, head_sha: pr.head.sha, integration_base_sha: pr.base.sha)
      return Result.new(:accepted, existing, nil) if existing && existing.status != "unavailable"

      assess(pr)
    rescue GithubClient::Error => error
      unavailable_after_provider_failure(error)
    rescue RequestingActorUnauthorized
      refused("requesting_actor_not_authorized")
    end

    private

    attr_reader :agent_run, :requested_by

    def project = @project ||= agent_run.project.reload
    def issue = @issue ||= agent_run.issue&.reload
    def eligible? = self.class.reassessable_producer?(agent_run) && pre_run_sha.present? && issue.present?
    def paused? = project.paused? || project.scheduler_paused? || project.quality_paused? || project.account.scheduler_paused? || issue.paused?
    def pre_run_sha = agent_run.external_metadata["pre_run_head_sha"]

    def assess(pr)
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?

      base = project.client.compare_summary(project.full_name, pre_run_sha, pr.base.sha)
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?

      result = project.client.compare_summary(project.full_name, pre_run_sha, pr.head.sha)
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?

      decision = AssessScope.call(agent_run:, base_comparison: base, result_comparison: result)
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?

      # A second provider read closes both range races. Do not publish a
      # decision for a range that is no longer the provider's current base/HEAD.
      current = project.client.pull_request(project.full_name, agent_run.source_pull_request_number)
      return refused("requesting_actor_not_authorized") unless requesting_actor_authorized?

      unless current.head.sha == pr.head.sha && current.base.sha == pr.base.sha
        return Result.new(:accepted, record("unavailable", "Provider base or head changed during scope reassessment", nil, nil, current.head.sha, current.base.sha), nil)
      end

      Result.new(:accepted, record(decision.status, decision.explanation, decision.base_imported_paths, decision.repair_authored_paths, current.head.sha, pr.base.sha), decision.failure_category)
    end

    def unavailable(message, provider_head)
      Result.new(:accepted, record("unavailable", message, [], [], provider_head), nil)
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
