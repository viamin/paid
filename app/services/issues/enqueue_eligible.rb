# frozen_string_literal: true

module Issues
  class EnqueueEligible
    def self.call(...)
      new(...).call
    end

    # @spec ISSUE-ENHANCEMENT-013 ISSUE-ENHANCEMENT-015 EAGER-QUEUE-020
    def self.goal_for(issue, project:)
      # A completed issue with a sufficient-context verdict was already assessed
      # as ready for implementation. Skip a second analyze/enhance cycle (#3851).
      return "create_pr" if issue.paid_state == "completed" && issue.last_analyzer_sufficient_context

      Automation::FeatureActivation.issue_auto_enhance_enabled?(project:, issue:) ? "analyze_issue" : "create_pr"
    end

    def initialize(issue, project:, skip_project_gate: false, no_runner_retry_count: 0, reconcile_produced_work: false)
      @issue = issue
      @project = project
      @skip_project_gate = skip_project_gate
      @no_runner_retry_count = no_runner_retry_count
      @reconcile_produced_work = reconcile_produced_work
    end

    def call
      # @spec AUTO-PICK-QUEUE-001
      # @spec EAGER-QUEUE-002
      unless project.auto_pick_enabled?
        log_project_deferred
        return nil
      end

      unless skip_project_gate || Issues::AutoPickProjectGate.call(project)
        log_project_deferred
        return nil
      end

      return nil unless confidence_delivery_released?

      run = issue.with_lock { enqueue_current_issue } # @spec MANUAL-RUN-RETRY-010
      return run unless @held_source
      unless @reconcile_produced_work
        record_recovery_hold(:inspection_pending)
        return run
      end

      reconcile_produced_work
    end

    private

    attr_reader :issue, :project
    attr_reader :skip_project_gate, :no_runner_retry_count

    def enqueue_current_issue
      unless eligible?
        log_ineligible
        return nil
      end

      goal = seeded_goal
      hold = issue.auto_pick_create_pr_admission_hold if goal == "create_pr"
      if @verified_source
        return unless hold && verified_recovery?(hold)
      elsif hold
        @held_source = hold
        log_implementation_work_held(hold)
        AgentRuns::AdmissionInbox.preserved_work(hold) unless @reconcile_produced_work
        return nil
      end

      intended_agent_type = RunnerSupport.intended_agent_type(
        preferred_agent_type: project.model_preferences["preferred_agent_type"]
      )

      existing_run = blocking_runs.find_by(project: project, issue: issue)
      if existing_run
        log_existing(existing_run)
        return existing_run
      end

      run = AgentRun.create!(project: project, issue: issue, goal: goal) do |agent_run| # @spec EAGER-QUEUE-001
        agent_run.agent_type = intended_agent_type
        agent_run.status = "queued"
        agent_run.trigger_type = "automatic"
        agent_run.auto_pick = true
        if hold
          agent_run.external_metadata = {
            AgentRuns::ProducedWorkRecovery::SOURCE_KEY => hold.id,
            AgentRuns::ProducedWorkRecovery::BRANCH_KEY => hold.branch_name
          }
        end
      end

      if run.previously_new_record?
        log_created(run)
      else
        log_existing(run)
      end

      run
    rescue ActiveRecord::RecordNotUnique => e
      message = e.cause&.message || e.message
      raise unless message&.include?("idx_agent_runs_unique_active_issue")

      goal = seeded_goal
      run = blocking_runs.find_by(project: project, issue: issue)
      if run
        log_existing(run)
        run
      else
        nil
      end
    end

    # @spec EAGER-QUEUE-020
    def reconcile_produced_work
      @recovery = AgentRuns::ProducedWorkRecovery.new(issue:, project:)
      @verified_source = @recovery.verify(@held_source)
      return record_recovery_hold(@recovery.reason) unless @verified_source

      issue.with_lock do
        project.reload
        run = enqueue_current_issue if project.id == issue.project_id && project.active?
        reason = @recovery.reason
        reason = :admission_changed if reason.nil? || reason == :artifacts_absent
        RecordProducedWorkHold.call(issue:, source: @held_source, reason: run ? :artifacts_absent : reason,
          evidence: @recovery.evidence, successor: run)
        run
      end
    end

    def record_recovery_hold(reason)
      RecordProducedWorkHold.call(issue:, source: @held_source, reason:, evidence: @recovery&.evidence || {})
      nil
    end

    def verified_recovery?(hold)
      return false unless @verified_source&.id == hold.id && @verified_source.updated_at == hold.updated_at

      @recovery.admissible?(hold)
    end

    def eligible?
      Automation::Strategies::AutoPick::DefaultCandidateSource
        .eligible_scope(project)
        .where(id: issue.id)
        .exists?
    end

    # @spec CONFIDENCE-DELIVERY-003 @spec CONFIDENCE-DELIVERY-005
    def confidence_delivery_released?
      return true unless issue.confidence_delivery?

      result = FeatureIntents::ReleaseIssue.call(issue: issue)
      return true if result.released?

      Rails.logger.info(log_context("enqueue_eligible.confidence_delivery_held", reason: result.reason))
      false
    end

    def seeded_goal
      self.class.goal_for(issue, project:)
    end

    def blocking_runs
      AgentRun.where(status: AgentRun::DEDUP_BLOCKING_STATUSES)
    end

    # @spec EAGER-QUEUE-018 AGENT-RETRY-017
    # Canonical admission honors the shared produced-work / rate-limit
    # refusal recorded for the issue's still-current failed create_pr
    # source, manual or automatic, so no seeding path can mint a blind
    # replacement implementation attempt.
    def log_implementation_work_held(hold)
      reason = hold.recoverable_rate_limited? ? "rate_limit_recovery_owned" : "implementation_work_produced"
      Rails.logger.info(log_context("enqueue_eligible.implementation_work_held",
        agent_run_id: hold.id, hold_reason: reason))
    end

    def log_created(run)
      Rails.logger.info(log_context("enqueue_eligible.created", agent_run_id: run.id))
    end

    def log_existing(run)
      Rails.logger.info(log_context("enqueue_eligible.existing", agent_run_id: run.id))
    end

    def log_ineligible
      Rails.logger.info(log_context("enqueue_eligible.ineligible"))
    end

    def log_project_deferred
      Rails.logger.info(log_context("enqueue_eligible.project_deferred"))
    end

    def log_context(message, extra = {})
      {
        message: message,
        project_id: project.id,
        issue_id: issue.id,
        issue_number: issue.github_number
      }.merge(extra)
    end
  end
end
