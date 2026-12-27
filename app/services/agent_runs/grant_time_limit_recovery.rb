# frozen_string_literal: true

module AgentRuns
  # Lets a project owner delegate one bounded fresh attempt for an issue
  # implementation that stopped on the per-run time-limit guardrail, when
  # ManualIssueCreatePrRetryPolicy's automatic path refuses it outright
  # (every guardrail violation, including time_limit, trips its
  # execution_budget_exhausted? guard). This is a distinct, explicitly
  # operator-triggered authorization, not a change to that automatic policy
  # or to the general AgentRunPolicy#retry? path (#5332): nothing here fires
  # from a run failure callback, a stale-run sweep, or a webhook, so a second
  # timeout, worker restart, or duplicate delivery cannot mint another
  # allowance — only this explicit call can, and the partial unique index on
  # `time_limit_recovery_grants` bounds it to one granted row per issue.
  #
  # Reuses the same artifact signal every sibling recovery policy in this
  # codebase relies on (`AgentRun#implementation_work_produced?`) as the
  # "verified absence of recoverable work" gate, and existing issue admission
  # (active-run uniqueness, pause state, cost budget) for ownership/explicit
  # stop/budget checks. #6398 will add a dedicated automatic reconciliation
  # outcome for the same artifact signal; this service owns only the standing
  # owner authorization path.
  # @spec TIME-LIMIT-RECOVERY-001 TIME-LIMIT-RECOVERY-002 TIME-LIMIT-RECOVERY-003 TIME-LIMIT-RECOVERY-004
  # @spec TIME-LIMIT-RECOVERY-005 TIME-LIMIT-RECOVERY-006
  class GrantTimeLimitRecovery
    Result = Data.define(:status, :grant, :reason) do
      def granted? = status == :granted
      def refused? = status == :refused
    end

    def self.call(...) = new(...).call

    def initialize(issue:, agent_run:, actor:)
      @issue = issue
      @agent_run = agent_run
      @actor = actor
    end

    def call
      # An absent actor cannot be the `granted_by` of a persisted decision
      # row (belongs_to, required), so this refusal is reported without
      # being recorded; a present-but-unauthorized actor still gets a
      # recorded refusal below.
      return Result.new(status: :refused, grant: nil, reason: :not_authorized) unless actor

      issue.with_lock do
        return refuse(nil, :not_authorized) unless authorized?
        return refuse(nil, :allowance_exhausted) if allowance_exhausted?

        target_run = target_run_for
        return refuse(nil, :no_time_limit_stop) unless target_run
        return refuse(target_run, :existing_active_run) if existing_active_run?(target_run)
        return refuse(target_run, :explicit_stop) if explicit_stop?
        cost_budget_allowed = cost_budget_allows?
        return refuse(target_run, :cost_budget_exhausted, cost_budget_allowed:) unless cost_budget_allowed
        return refuse(target_run, work_produced_reason(target_run), cost_budget_allowed:) if target_run.implementation_work_produced?

        grant!(target_run, cost_budget_allowed:)
      end
    end

    private

    attr_reader :issue, :agent_run, :actor

    def project = issue.project
    def account = project.account

    def authorized?
      actor.has_role?(:owner, account)
    end

    def allowance_exhausted?
      TimeLimitRecoveryGrant.granted.where(issue:).exists?
    end

    # The authorized run must be the most recent create_pr run; a later
    # terminal attempt supersedes an earlier timeout.
    def target_run_for
      latest_run = issue.agent_runs
        .where(goal: "create_pr")
        .order(created_at: :desc, id: :desc)
        .first
      return unless latest_run && latest_run.id == agent_run&.id
      return unless latest_run.status.in?(AgentRun::FAILURE_STATUSES)
      return unless latest_run.guardrail_violation_type == "time_limit"

      latest_run
    end

    def existing_active_run?(target_run)
      AgentRun.where(project:, issue:, status: AgentRun::DEDUP_BLOCKING_STATUSES)
        .where.not(id: target_run.id).exists?
    end

    def explicit_stop?
      project.paused? || project.scheduler_paused? || project.quality_paused? ||
        account.scheduler_paused? || issue.paused?
    end

    def cost_budget_allows?
      CostBudgets::Check.call(project).fetch(:allowed)
    end

    # `implementation_work_produced?` ORs together a retained-but-uninspected
    # workspace with every confirmed artifact signal (commit, PR, created
    # issue, observable execution). Distinguish the two for the refusal
    # reason: a retained workspace means the absence of recoverable work is
    # not yet verified; the other signals mean work was positively found.
    def work_produced_reason(target_run)
      target_run.failed_workspace_retained? ? :inventory_unavailable : :recoverable_work_present
    end

    def grant!(target_run, cost_budget_allowed:)
      evidence = evidence_for(target_run, cost_budget_allowed:)
      successor = create_successor!(target_run)
      target_run.retry!(
        decision_point: "time_limit_recovery_grant",
        signals: { source: "owner_authorization", granted_by_id: actor.id },
        result: { new_agent_run_id: successor.id }
      )
      grant = TimeLimitRecoveryGrant.create!(
        account:, project:, issue:, agent_run: target_run, granted_by: actor,
        successor_agent_run: successor, status: "granted", evidence:
      )
      ProcessRunQueueJob.perform_later
      Result.new(status: :granted, grant:, reason: nil)
    end

    def create_successor!(target_run)
      AgentRun.create!(
        project:, issue:, initiating_user: actor,
        runner: target_run.runner, agent_type: target_run.agent_type, custom_prompt: target_run.custom_prompt,
        plan_doc_source: target_run.plan_doc_source, goal: target_run.goal, priority_tier: target_run.priority_tier,
        review_depth_snapshot: target_run.review_depth_snapshot,
        **target_run.maintenance_context_attributes,
        source_pull_request_number: target_run.source_pull_request_number,
        trigger_type: "manual", status: "queued",
        external_metadata: target_run.external_metadata.merge(
          AgentRun::MANUAL_RETRY_ATTEMPT_METADATA_KEY => target_run.manual_retry_attempt + 1,
          AgentRun::MANUAL_RETRY_PARENT_METADATA_KEY => target_run.id,
          "time_limit_recovery_authorization" => true
        )
      )
    end

    def refuse(target_run, reason, cost_budget_allowed: nil)
      grant = TimeLimitRecoveryGrant.create!(
        account:, project:, issue:, agent_run: target_run, granted_by: actor,
        status: "refused", reason: reason.to_s, evidence: evidence_for(target_run, cost_budget_allowed:)
      )
      Result.new(status: :refused, grant:, reason:)
    end

    def evidence_for(target_run, cost_budget_allowed: nil)
      base = {
        "issue_id" => issue.id,
        "allowance_exhausted" => allowance_exhausted?,
        "explicit_stop" => explicit_stop?,
        "cost_budget_allowed" => cost_budget_allowed.nil? ? cost_budget_allows? : cost_budget_allowed
      }
      return base unless target_run

      base.merge(
        "agent_run_id" => target_run.id,
        "workspace_retained" => target_run.failed_workspace_retained?,
        "implementation_work_produced" => target_run.implementation_work_produced?,
        "result_commit_sha" => target_run.result_commit_sha,
        "unpublished_result_commit_sha" => target_run.unpublished_result_commit_sha,
        "pull_request_number" => target_run.pull_request_number,
        "created_issue_number" => target_run.created_issue_number,
        "existing_active_run" => existing_active_run?(target_run)
      )
    end
  end
end
