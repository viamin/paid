# frozen_string_literal: true

module Workflows
  # Rehydrates only the isolated LLM environment, then continues at the PR gate.
  class SourceClosureRecoveryWorkflow < BaseWorkflow
    # Includes the bounded assessment, post-publication work, and cleanup.
    EXECUTION_TIMEOUT = 40.minutes.to_i
    ASSESSMENT_SCHEDULE_TO_CLOSE_TIMEOUT = 10.minutes.to_i
    ASSESSMENT_RETRY_POLICY = Temporalio::RetryPolicy.new(
      initial_interval: 15, max_interval: 2.minutes, backoff_coefficient: 2, max_attempts: 3
    )

    # @spec PARTIAL-CLOSEOUT-044 PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-061 PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-073
    def execute(input)
      agent_run_id = input.fetch(:agent_run_id)
      project_id = input.fetch(:project_id)
      goal = input.fetch(:goal, "create_pr")
      run_activity(Activities::ProvisionContainerActivity, { agent_run_id: }, timeout: 60)
      return { agent_run_id:, waiting: true } unless assess_source_closure_or_park(agent_run_id, input[:operator_authorized],
        source_revision: input[:publication_commit_sha])

      pr_input = { agent_run_id: }
      if Temporalio::Workflow.patched("source-closure-recovery-pinned-revision-v1")
        pr_input[:expected_head_sha] = input.fetch(:commit_sha)
      end
      pr_result = run_activity(Activities::CreatePullRequestActivity, pr_input, timeout: 120)
      return park_branch_mismatch(agent_run_id, pr_result) if pr_result[:revision_mismatch]

      finish_closeout(agent_run_id, project_id, pr_result, goal) unless pr_result[:skipped] || pr_result[:pull_request_url].blank?
      { agent_run_id:, recovered: true }
    rescue => e
      raise_if_canceled!(e)
      run_cleanup_activity(Activities::MarkAgentRunFailedActivity,
        { agent_run_id:, error: unwrap_error_message(e), failure_type: unwrap_error_type(e) }, timeout: 30)
      raise
    ensure
      if agent_run_id.present?
        run_cleanup_activity(Activities::CleanupContainerActivity, { agent_run_id: },
          start_to_close_timeout: 120, schedule_to_close_timeout: 300,
          retry_policy: AgentExecutionWorkflow::CLEANUP_RETRY_POLICY)
      end
    end

    private

    # @spec PARTIAL-CLOSEOUT-073
    def park_branch_mismatch(agent_run_id, publication_result)
      options = { agent_run_id:, category: "branch_mismatch", attempts: ASSESSMENT_RETRY_POLICY.max_attempts, auto_retry: false }
      if Temporalio::Workflow.patched("source-closure-recovery-revision-observation-v1") && publication_result[:revision_comparison].present?
        options[:revision_observation] = {
          expected_head_sha: publication_result[:expected_head_sha],
          observed_head_sha: publication_result[:observed_head_sha],
          comparison: publication_result[:revision_comparison]
        }
      end
      park_source_closure_recovery(**options)
      { agent_run_id:, waiting: true }
    end

    # The authorized publication revision is reassessed before the
    # expected-head guard runs again, so the verdict describes the head that
    # will actually be published.
    # @spec PARTIAL-CLOSEOUT-073
    def assess_source_closure_or_park(agent_run_id, operator_authorized, source_revision: nil)
      extended_budget = Temporalio::Workflow.patched("source-closure-recovery-cli-budget-v1")
      assessment_input = { agent_run_id: }
      assessment_input[:extended_cli_budget] = true if extended_budget
      if source_revision.present? && Temporalio::Workflow.patched("source-closure-recovery-revision-reassessment-v1")
        assessment_input[:source_revision] = source_revision
      end
      deadline = extended_budget ? { timeout: 540, schedule_to_close_timeout: 1800 } : { timeout: 120, **assessment_schedule_options }
      run_activity(Activities::AssessSourceClosureActivity, assessment_input, **deadline,
        retry_policy: ASSESSMENT_RETRY_POLICY)
      true
    rescue => e
      raise_if_canceled!(e)
      category = activity_failure_category(e)
      if category.nil? && e.cause.is_a?(Temporalio::Error::TimeoutError) &&
          Temporalio::Workflow.patched("source-closure-timeout-cause-v1")
        category = "timeout"
      end
      raise unless retry_exhausted_activity_error?(e) && Llm::AnalyzePartialCloseout::RECOVERABLE_CATEGORIES.include?(category)
      if category == "unsuccessful_response"
        raise unless Temporalio::Workflow.patched("source-closure-retry-unsuccessful-response-v1")
      end

      park_source_closure_recovery(
        agent_run_id:, category:, attempts: ASSESSMENT_RETRY_POLICY.max_attempts,
        auto_retry: automatic_retry?(operator_authorized)
      )
      false
    end

    def assessment_schedule_options
      return {} unless Temporalio::Workflow.patched("source-closure-recovery-deadline-v1")

      { schedule_to_close_timeout: ASSESSMENT_SCHEDULE_TO_CLOSE_TIMEOUT }
    end

    def automatic_retry?(operator_authorized)
      return true if Temporalio::Workflow.patched("source-closure-recovery-operator-auto-retry-v1")

      !operator_authorized
    end

    # @spec PARTIAL-CLOSEOUT-044 TEMPORAL-ORCHESTRATION-017
    def park_source_closure_recovery(agent_run_id:, category:, attempts:, auto_retry:, revision_observation: nil)
      # TODO(#5268): remove after the patch-guard sweep confirms no
      # pre-control-routing SourceClosureRecoveryWorkflow history remains.
      control_route = Temporalio::Workflow.patched("source-closure-recovery-control-routing-v1")
      routing = control_route ? { task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120 } : {}
      input = { agent_run_id:, category:, attempts: }
      input[:auto_retry] = auto_retry if Temporalio::Workflow.patched("source-closure-recovery-auto-retry-v1")
      input[:revision_observation] = revision_observation if revision_observation
      run_activity(Activities::ParkSourceClosureRecoveryActivity, input, timeout: 30, **routing)
    end

    def finish_closeout(agent_run_id, project_id, pr_result, goal)
      reconcile_result = run_activity(Activities::ReconcilePartialCloseoutActivity, { agent_run_id: }, timeout: 120)
      run_activity(Activities::AdvancePartialCloseoutActivity, { agent_run_id: }, timeout: 30)
      publish_issue_result(agent_run_id, pr_result[:pull_request_url], reconcile_result[:gaps_remain])
      request_review(project_id, pr_result[:pull_request_number])
      run_post_pr_steps(agent_run_id, pr_result, goal) if Temporalio::Workflow.patched("source-closure-recovery-post-pr-v1")
    end

    def publish_issue_result(agent_run_id, pull_request_url, gaps_remain)
      activity = gaps_remain ? Activities::PostPartialCloseoutEvidenceActivity : Activities::UpdateIssueWithPrActivity
      run_activity(activity, { agent_run_id:, pull_request_url: }, timeout: 30)
    end

    def request_review(project_id, pr_number)
      run_activity(Activities::RequestReviewActivity, { project_id:, pr_number: }, timeout: 60)
    rescue Temporalio::Error::CanceledError
      raise
    rescue => e
      Temporalio::Workflow.logger.warn(
        message: "agent_execution.review_bot_request_failed", project_id:, pr_number:, error: e.message
      )
    end

    def run_post_pr_steps(agent_run_id, pr_result, goal)
      best_effort_activity(Activities::CaptureScreenshotsActivity, { agent_run_id: }, timeout: 900,
        heartbeat_timeout: DEFAULT_HEARTBEAT_TIMEOUT)
      best_effort_activity(Activities::DraftDecisionRecordActivity, { agent_run_id: }, timeout: 60)
      return unless goal == "create_feature"

      plan_doc_source = pr_result[:pull_request_url] || "PR ##{pr_result[:pull_request_number]}"
      best_effort_activity(Activities::ChainLidPlanningActivity, { agent_run_id:, plan_doc_source: }, timeout: 30)
    end

    def best_effort_activity(activity, input, **options)
      run_activity(activity, input, **options, retry_policy: AgentExecutionWorkflow::NO_RETRY)
    rescue Temporalio::Error::CanceledError
      raise
    rescue => e
      Temporalio::Workflow.logger.warn(
        message: "source_closure_recovery.post_pr_step_failed", agent_run_id: input[:agent_run_id],
        activity: activity.name, error_class: e.class.name, error: e.message
      )
    end
  end
end
