# frozen_string_literal: true

module AgentRuns
  # Owns eligibility and successor construction for issue-less manual retries.
  # The generic retry mechanism deliberately does not know these use-case rules.
  # @spec MANUAL-RUN-RETRY-002 MANUAL-RUN-RETRY-003 MANUAL-RUN-RETRY-004 MANUAL-RUN-RETRY-006 MANUAL-RUN-RETRY-009
  class ManualRunRetryPolicy
    ACTIVE_LID_PLANNING_STATUSES = %w[queued running paused rate_limited].freeze
    ACTIVE_LID_PLANNING_CONSTRAINT = "idx_agent_runs_unique_active_lid_planning"

    Assessment = Data.define(:eligible?, :reason, :attempt)

    def assess(agent_run, retry_number: next_attempt(agent_run))
      attempt = retry_number
      return Assessment.new(false, :retry_budget_exhausted, attempt) if attempt > AgentRun::MAX_MANUAL_RETRY_ATTEMPTS
      return Assessment.new(false, :not_manual, attempt) unless agent_run.manual?
      return Assessment.new(false, :bootstrap_readiness_goal, attempt) if agent_run.bootstrap_readiness_goal?
      return Assessment.new(false, :layered_verification_goal, attempt) if agent_run.layered_verification_goal?
      return Assessment.new(false, :issue_attached, attempt) if agent_run.issue_id.present?
      return Assessment.new(false, :source_pr_attached, attempt) if agent_run.source_pull_request_number.present?
      return Assessment.new(false, :not_failed, attempt) unless agent_run.status.in?(AgentRun::FAILURE_STATUSES)
      return Assessment.new(false, :rate_limit_recovery_owned, attempt) if agent_run.recoverable_rate_limited?
      return Assessment.new(false, :project_retry_disabled, attempt) unless agent_run.project&.retry_failed_manual_runs?
      return Assessment.new(false, :implementation_work_produced, attempt) if agent_run.implementation_work_produced?
      return Assessment.new(false, :active_lid_planning_run, attempt) if active_lid_planning_run?(agent_run)

      Assessment.new(true, :eligible, attempt)
    end

    def next_attempt(agent_run)
      agent_run.manual_retry_attempt + 1
    end

    def maximum_attempts
      AgentRun::MAX_MANUAL_RETRY_ATTEMPTS
    end

    def attempt_class
      AgentRun
    end

    def build_successor!(original, attempt)
      AgentRun.create!(
        project: original.project,
        initiating_user: original.initiating_user,
        runner: original.fresh_queue_selection_attributes[:runner],
        agent_type: original.agent_type,
        custom_prompt: original.custom_prompt,
        plan_doc_source: original.plan_doc_source,
        goal: original.goal,
        priority_tier: original.priority_tier,
        # @spec MAINT-015 — blind retries preserve the maintenance context
        # snapshot verbatim; a new investigation is a new run.
        **original.maintenance_context_attributes,
        trigger_type: "manual",
        status: "queued",
        external_metadata: original.fresh_queue_selection_attributes[:external_metadata].merge(
          AgentRun::MANUAL_RETRY_ATTEMPT_METADATA_KEY => attempt,
          AgentRun::MANUAL_RETRY_PARENT_METADATA_KEY => original.id
        )
      )
    end

    def duplicate_active_run_conflict?(error)
      error.cause&.result&.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME) == ACTIVE_LID_PLANNING_CONSTRAINT
    end

    def duplicate_claim_conflict?(error)
      duplicate_active_run_conflict?(error)
    end

    def conflict_reason(_error)
      :active_lid_planning_run
    end

    def record_claim!(agent_run, successor:, decision_point:, retry_number:)
      agent_run.retry!(
        decision_point:,
        signals: retry_signals(retry_number),
        result: { new_agent_run_id: successor.id, reason: "retry_claimed" }
      )
    end

    def record_skip!(agent_run, reason:, decision_point:, retry_number:)
      OrchestrationDecision.record(
        project: agent_run.project,
        agent_run:,
        decision_point:,
        action: "manual_failed_run_auto_retry",
        status: "noop",
        signals: retry_signals(retry_number).merge(reason: reason.to_s),
        result: { reason: reason.to_s }
      )
    end

    private

    def retry_signals(attempt)
      { attempt:, max_attempts: maximum_attempts }
    end

    def active_lid_planning_run?(agent_run)
      return false unless agent_run.goal == "lid_planning"

      AgentRun.where(project: agent_run.project, goal: "lid_planning", status: ACTIVE_LID_PLANNING_STATUSES)
        .where.not(id: agent_run.id)
        .exists?
    end
  end
end
