# frozen_string_literal: true

module Issues
  # Queue-seeding orchestration wrapper around
  # {Automation::Strategies::AutoPick}.
  #
  # Responsibilities kept here (orchestration):
  # - Running the pure-policy strategy and executing the resulting
  #   decision — creating the queued {AgentRun} with the run's intended
  #   agent_type, and leaving +runner_id+ nil so the queue processor can
  #   late-bind a runnable runner at dequeue time (#2563).
  # - Race-safe handling of the +idx_agent_runs_unique_active_issue+
  #   unique index (returning the run created by a competing picker) and
  #   structured logging of the selection/dedup outcome.
  #
  # Selection and ordering rules themselves live in
  # {Automation::Strategies::AutoPick} and its +CandidateSource+, so any
  # future work-item provider can plug in without changing this service.
  #
  # Returns the created (or existing) {AgentRun}, or +nil+ when no
  # eligible issue is found or the guards defer the pick.
  class AutoPick
    PAID_READY_LABEL = "paid-ready"

    # Returns the Set of issue IDs from +displayed_issues+ that are
    # currently eligible for auto-picking. Scoping to the displayed
    # issues helps limit query cost and focuses results on the currently
    # displayed subset.
    def self.eligible_issue_ids(displayed_issues)
      Automation::Strategies::AutoPick::DefaultCandidateSource
        .eligible_issue_ids(displayed_issues)
    end

    def initialize(project)
      @project = project
    end

    def call
      gate = Issues::AutoPickProjectGate.new(@project)
      return nil unless gate.call

      issue = nil
      agent_run = nil
      excluded = []
      context = Automation::Context.build(record: nil, project: @project,
        metadata: { excluded_issue_ids: excluded, candidate_selection: {} })
      # @spec AGENT-RETRY-020
      loop do
        decision = strategy.evaluate(context).decisions.first
        return nil if decision.nil? || decision.type == "noop"

        issue = @project.issues.find_by(id: decision.payload.fetch(:issue_id))
        return nil unless issue && !excluded.include?(issue.id)

        goal = decision.type == "queue_analyze_issue_run" ? "analyze_issue" : "create_pr"
        agent_run = issue.with_lock do
          hold = issue.auto_pick_create_pr_admission_hold if goal == "create_pr"
          if hold
            AgentRuns::AdmissionInbox.preserved_work(hold)
            next
          end

          create_agent_run(issue, goal:)
        end
        break if agent_run

        excluded << issue.id
      end

      Rails.logger.info(
        message: "auto_pick.issue_selected",
        project_id: @project.id,
        issue_id: issue.id,
        issue_number: issue.github_number,
        agent_run_id: agent_run.id
      )

      agent_run
    rescue ActiveRecord::RecordNotUnique => e
      message = e.cause&.message || e.message
      raise unless message&.include?("idx_agent_runs_unique_active_issue")

      # Another process already created a run for this issue.
      # Re-query for the existing active/queued run so callers can use
      # it.
      existing_run = AgentRun.find_by(
        project: @project,
        issue: issue,
        status: AgentRun::AUTO_PICK_BLOCKING_STATUSES
      )

      if existing_run
        Rails.logger.info(
          message: "auto_pick.duplicate_existing_run",
          project_id: @project.id,
          issue_id: issue&.id,
          agent_run_id: existing_run.id
        )
        existing_run
      else
        Rails.logger.info(
          message: "auto_pick.duplicate_skipped",
          project_id: @project.id,
          issue_id: issue&.id
        )
        nil
      end
    end

    private

    def strategy
      @strategy ||= Automation::Strategies::Select.call(
        strategy_type: :auto_pick,
        project: @project
      )
    end

    def create_agent_run(issue, goal: "create_pr")
      AgentRun.create!(
        project: @project,
        issue: issue,
        initiating_user: nil,
        agent_type: RunnerSupport.intended_agent_type(
          preferred_agent_type: @project.model_preferences["preferred_agent_type"]
        ),
        status: "queued",
        trigger_type: "automatic",
        auto_pick: true,
        goal: goal
      )
    end
  end
end
