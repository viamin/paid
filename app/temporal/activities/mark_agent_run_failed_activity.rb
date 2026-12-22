# frozen_string_literal: true

module Activities
  class MarkAgentRunFailedActivity < BaseActivity
    activity_name "MarkAgentRunFailed"

    EXPECTED_ISSUE_ANALYSIS_FAILURE_TYPES = %w[
      AnalyzeIssueInvalidJson
      AnalyzeIssueLlmFailed
      RateLimit
      UntrustedIssue
    ].freeze

    def execute(input)
      agent_run_id = input[:agent_run_id]
      error = input[:error]
      failure_type = input[:failure_type]
      agent_run = AgentRun.find(agent_run_id)
      error = timeout_error_with_diagnostics(agent_run, error)

      agent_run.with_lock do
        agent_run.reload

        # Don't overwrite a more specific terminal status (e.g. "timeout")
        # that was already set by the activity that detected the failure.
        if agent_run.finished?
          agent_run.log!("system", "Agent run already #{agent_run.status}, skipping fail! (error: #{error})")
        else
          agent_run.fail!(error: error)
          agent_run.log!("system", "Agent run failed: #{error}")
        end
        record_pr_repair_failure(agent_run)
      end
      # @spec FOCUSED-RUN-006
      record_draft_review_round_if_needed(agent_run)
      record_unexpected_issue_analysis_failure!(agent_run, failure_type)
      record_technical_enhancement_stop!(agent_run)

      # Always trigger queue processing so remaining queued runs get claimed.
      # This is safe because ProcessRunQueueJob is idempotent (advisory lock +
      # SKIP LOCKED). Without this, runs that were already marked failed by
      # RunAgentActivity would skip queue processing entirely.
      ProcessRunQueueJob.perform_later

      # Update issue state for failure statuses so it doesn't stay stuck in
      # "in_progress". Preserve cancellation and successful terminal states.
      # Review-goal failures restore the issue to "completed" rather than
      # marking it "failed" — the underlying PR work succeeded; only the
      # follow-up review run failed. Using "completed" keeps auto-pick
      # unblocked and lets the scanner re-evaluate the PR on the next cycle.
      #
      # Recoverable rate-limited runs (runner unavailable / transient infra,
      # awaiting an in-place re-queue by StaleRunDetectorJob) keep the issue
      # "in_progress": flipping it to "failed" would arm the auto-pick re-enqueue
      # pump and mint a duplicate run that supersedes this one — the churn loop
      # that caused hundreds of wasted runs per issue.
      if agent_run.issue && agent_run.status.in?(AgentRun::FAILURE_STATUSES)
        issue = agent_run.issue
        issue.with_lock do
          target_state =
            if agent_run.recoverable_rate_limited?
              "in_progress"
            elsif agent_run.review_goal?
              "completed"
            elsif agent_run.create_pr_goal? && issue.paid_state == "manual_review"
              "manual_review"
            elsif agent_run.enhance_issue_goal? && agent_run.issue.paid_state == "manual_review"
              "manual_review"
            elsif agent_run.issue.source == Issue::SYNTHETIC_CODE_SCANNING_SOURCE && agent_run.issue.github_state != "open"
              # The alert was fixed/dismissed upstream between queuing and
              # execution (caught by BuildIssuePrompt's pre-run refresh, which
              # already closed the synthetic issue's github_state). Nothing to
              # remediate, so this isn't a failure.
              "completed"
            elsif agent_run.issue.source == Issue::SYNTHETIC_CODE_SCANNING_SOURCE && agent_run.issue.paid_state == "manual_review"
              # The evidence gate in BuildIssuePrompt's pre-run refresh parks the
              # synthetic issue in manual_review with a diagnostic before the
              # failure propagates. Flipping it to "failed" would clear
              # manual_review_reason via the Issue callback and re-arm the
              # auto-pick re-enqueue pump for a run that deterministic evidence
              # validation just blocked.
              # @spec GITHUB-SYNC-019
              "manual_review"
            elsif draft_create_pr_recovery?(agent_run)
              "manual_review"
            else
              "failed"
            end
          if record_issue_analysis_backoff?(agent_run)
            issue.record_issue_analysis_backoff!(paid_state: target_state)
          elsif issue.paid_state != target_state
            attributes = { paid_state: target_state }
            attributes[:manual_review_reason] = draft_create_pr_recovery_reason(agent_run) if draft_create_pr_recovery?(agent_run)
            issue.update!(attributes)
          end
        end

        # A GitHub App permission rejection is permanent — it fails identically
        # on every retry until the App's permissions change (e.g. granting the
        # workflows permission) or a PAT push fallback is enabled. Abandon the
        # issue from auto-pick so it doesn't re-enqueue into an infinite loop,
        # and surface the actionable cause on the issue. Only issue-scoped
        # create/analyze goals re-enqueue; review and other goals don't loop.
        if agent_run.push_permission_rejection? && agent_run.goal.in?(%w[create_pr analyze_issue])
          handle_push_permission_rejection(agent_run)
        end
      end

      # @spec MANUAL-RUN-RETRY-001
      schedule_manual_run_retry_if_eligible(agent_run)
      # @spec MANUAL-RUN-RETRY-010
      schedule_manual_issue_create_pr_retry_if_eligible(agent_run)
      # @spec PARTIAL-CLOSEOUT-056
      schedule_acceptance_audit_retry_if_eligible(agent_run)
      schedule_technical_enhancement_recovery_if_eligible(agent_run)

      logger.info(
        message: "agent_execution.failed",
        agent_run_id: agent_run_id,
        error: error
      )

      check_auth_failure(agent_run, error)

      { agent_run_id: agent_run_id }
    end

    private

    PUSH_PERMISSION_COMMENT_MARKER = "<!-- paid: push-permission-rejection -->"

    # @spec OPERATOR-INBOX-002M
    def draft_create_pr_recovery?(agent_run)
      draft_pull_request_for(agent_run).present?
    end

    def draft_create_pr_recovery_reason(agent_run)
      pull_request = draft_pull_request_for(agent_run)
      Inbox::ManualReviewRecovery.create_pr_reason(number: pull_request.github_number, error: agent_run.error_message)
    end

    def draft_pull_request_for(agent_run)
      @draft_pull_requests ||= {}
      return @draft_pull_requests[agent_run.id] if @draft_pull_requests.key?(agent_run.id)
      return @draft_pull_requests[agent_run.id] = nil unless agent_run.create_pr_goal? && agent_run.issue

      pull_request_number = draft_pull_request_number_for(agent_run)
      return @draft_pull_requests[agent_run.id] = nil unless pull_request_number

      @draft_pull_requests[agent_run.id] = agent_run.project.issues.find_by(
        is_pull_request: true, github_state: "open", pr_review_phase: Issue::DRAFT_PHASES,
        github_number: pull_request_number
      )
    end

    def draft_pull_request_number_for(agent_run)
      return agent_run.pull_request_number if agent_run.pull_request_number

      draft_numbers = agent_run.project.issues
        .where(is_pull_request: true, github_state: "open", pr_review_phase: Issue::DRAFT_PHASES)
        .select(:github_number)
      agent_run.issue.agent_runs
        .where(goal: "create_pr", pull_request_number: draft_numbers,
          status: AgentRun::TERMINAL_FAILURE_STATUSES + [ "retried" ])
        .order(completed_at: :desc, id: :desc)
        .pick(:pull_request_number)
    end

    def timeout_error_with_diagnostics(agent_run, error)
      return error unless error == AgentRun::ACTIVITY_TIMEOUT_MESSAGE
      return error unless agent_run.analyze_issue_goal?

      agent_run.issue_analysis_timeout_message(error)
    end

    def record_issue_analysis_backoff?(agent_run) # @spec ISSUE-ANALYSIS-010 ISSUE-ANALYSIS-011 ISSUE-ANALYSIS-018
      agent_run.auto_pick? &&
        agent_run.analyze_issue_goal? &&
        agent_run.status == "failed" &&
        (agent_run.provider_unavailable? || agent_run.unexpected_issue_analysis_application_error?)
    end

    # @spec AUTO-MERGE-021
    def record_pr_repair_failure(run)
      return unless run.existing_pr? && run.create_pr_goal? && run.status == "failed"

      key = PullRequests::RepeatedRepairFailure::FAILURE_KEY
      return if run.external_metadata.key?(key)

      code = PullRequests::RepeatedRepairFailure.failure_code(run)
      run.update!(external_metadata: run.external_metadata.merge(key => code)) if code
    end

    # @spec ISSUE-ENHANCEMENT-021
    def record_technical_enhancement_stop!(agent_run)
      classification = IssueEnhancements::TechnicalStopRecovery.classification(agent_run.error_message)
      return unless classification && agent_run.automatic? && agent_run.enhance_issue_goal? && agent_run.issue

      previous = agent_run.external_metadata.fetch(IssueEnhancements::TechnicalStopRecovery::METADATA_KEY, {})
      agent_run.update!(external_metadata: agent_run.external_metadata.merge(
        IssueEnhancements::TechnicalStopRecovery::METADATA_KEY => previous.merge(
          "classification" => classification,
          "issue_revision" => agent_run.issue.github_updated_at&.iso8601,
          "attempt" => previous.fetch("attempt", 0),
          "root_run_id" => previous.fetch("root_run_id", agent_run.id)
        )
      ))
      return if agent_run.issue.paid_state == "manual_review"

      IssueEnhancements::StopForManualReview.call(
        project: agent_run.project, issue: agent_run.issue,
        reason: IssueEnhancements::TechnicalStopRecovery.manual_review_reason(classification)
      )
    end

    # @spec ISSUE-ENHANCEMENT-021
    def schedule_technical_enhancement_recovery_if_eligible(agent_run)
      metadata = agent_run.external_metadata[IssueEnhancements::TechnicalStopRecovery::METADATA_KEY]
      return unless metadata

      RecoverTechnicalEnhancementStopJob.set(wait: 5.minutes).perform_later(agent_run.id)
    end

    # Preserve unexpected application failures as their own terminal category.
    # The original error message stays on AgentRun and the workflow re-raises
    # the original exception, preserving Temporal's diagnostic trace.
    # @spec ISSUE-ANALYSIS-018
    def record_unexpected_issue_analysis_failure!(agent_run, failure_type)
      return unless unexpected_issue_analysis_failure?(agent_run, failure_type)

      agent_run.update!(external_metadata: agent_run.external_metadata.to_h.merge(
        "issue_analysis_failure" => {
          "category" => "unexpected_application_error",
          "failure_type" => failure_type
        }
      ))
    end

    def unexpected_issue_analysis_failure?(agent_run, failure_type)
      agent_run.auto_pick? &&
        agent_run.analyze_issue_goal? &&
        agent_run.status == "failed" &&
        failure_type.present? &&
        !expected_issue_analysis_failure_type?(failure_type) &&
        !agent_run.provider_unavailable?
    end

    def expected_issue_analysis_failure_type?(failure_type)
      EXPECTED_ISSUE_ANALYSIS_FAILURE_TYPES.include?(failure_type)
    end

    # Failed manual runs with no issue/PR attachment (create_feature,
    # create_issue, lid_planning, issue-less create_pr) get no retry-arming
    # from the `agent_run.issue && ...` branch above, so without this they
    # are only discoverable by browsing the agent runs page (#4222). Mirrors
    # that branch's issue-driven backoff re-enqueue, but mints a fresh
    # AgentRun (RetryFailedManualRunJob) since there is no issue to carry
    # the retry state.
    # @spec MANUAL-RUN-RETRY-001 MANUAL-RUN-RETRY-009
    def schedule_manual_run_retry_if_eligible(agent_run)
      RetryableAttempts::RetryAttempt.new(
        policy: AgentRuns::ManualRunRetryPolicy.new,
        decision_point: "manual_failed_run_auto_retry"
      ).schedule(
        attempt: agent_run,
        job_class: RetryFailedManualRunJob,
        delay: RetryFailedManualRunJob.method(:retry_delay)
      )
    end

    def schedule_manual_issue_create_pr_retry_if_eligible(agent_run)
      return unless AgentRuns::ManualIssueCreatePrRetryPolicy.manual_issue_create_pr_run?(agent_run)

      AgentRuns::ManualIssueCreatePrRetryPolicy.new.schedule(agent_run)
    end

    # A transiently failed report-only acceptance audit gets one bounded
    # delayed retry through the shared retry mechanism instead of waiting
    # for the periodic sweep to observe the failure. Non-transient failures
    # and an exhausted per-revision budget record a durable skip reason.
    # @spec PARTIAL-CLOSEOUT-056
    def schedule_acceptance_audit_retry_if_eligible(agent_run)
      return unless AgentRuns::AcceptanceAuditRetryPolicy.acceptance_audit_run?(agent_run)

      RetryableAttempts::RetryAttempt.new(
        policy: AgentRuns::AcceptanceAuditRetryPolicy.new,
        decision_point: "acceptance_audit_auto_retry"
      ).schedule(
        attempt: agent_run,
        job_class: AcceptanceAuditRetryJob,
        delay: AcceptanceAuditRetryJob.method(:retry_delay)
      )
    end

    def check_auth_failure(agent_run, error_message)
      checker = GithubTokens::AuthFailureChecker.new(error_message: error_message)
      matched_pattern = checker.call
      return unless matched_pattern

      github_token = agent_run.project&.github_token
      return unless github_token

      logger.info(
        message: "github_token.auth_failure_check",
        agent_run_id: agent_run.id,
        token_id: github_token.id,
        error_pattern: matched_pattern.source
      )

      GithubTokenValidationJob.perform_later(github_token.id)
    rescue => e
      logger.warn(
        message: "github_token.auth_failure_check_error",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error_message: e.message.to_s.truncate(200)
      )
    end

    # Parks the issue from auto-pick (so the missing-permission push rejection
    # can't loop) and posts a comment explaining the actionable cause. Never
    # raises — the run is already marked failed, so a comment/abandon error
    # must not block queue processing or other bookkeeping.
    def handle_push_permission_rejection(agent_run)
      issue = agent_run.issue
      return unless issue

      reason = "the GitHub App installation token lacks the `workflows` permission " \
               "for a push under `.github/workflows/`. Grant the App the workflows " \
               "permission (or enable the project's PAT push fallback) and re-trigger " \
               "the run."
      issue.abandon_due_to_push_permission_rejection!(reason: reason)
      post_push_permission_comment(agent_run, issue)
    rescue => e
      logger.warn(
        message: "agent_execution.push_permission_rejection_handling_failed",
        agent_run_id: agent_run.id,
        issue_id: issue&.id,
        error_class: e.class.name,
        error_message: e.message.to_s.truncate(200)
      )
    end

    def post_push_permission_comment(agent_run, issue)
      project = agent_run.project
      client = project&.client
      return unless project && client && issue.github_number.present?
      return if push_permission_comment_present?(client, project, issue)

      body = [
        PUSH_PERMISSION_COMMENT_MARKER,
        "**Push blocked: missing GitHub App permission**",
        "",
        "Paid could not push this change because the `paid-agents` GitHub App " \
          "installation token lacks the `workflows` permission for a change under " \
          "`.github/workflows/`. This is permanent until the App's permissions change, " \
          "so the issue is parked from automatic retries to avoid a loop.",
        "",
        "**Next steps:**",
        "- Grant the `paid-agents` App the `workflows` permission (and approve it), or",
        "- Enable the project's PAT push fallback with a workflow-scoped PAT.",
        "",
        "Then re-trigger the run to resume."
      ].join("\n")

      client.add_comment(project.full_name, issue.github_number, body)
      logger.info(
        message: "github_integration.push_permission_comment_posted",
        agent_run_id: agent_run.id,
        issue_id: issue.id,
        issue_number: issue.github_number
      )
    rescue GithubClient::Error => e
      logger.warn(
        message: "github_integration.push_permission_comment_failed",
        agent_run_id: agent_run.id,
        issue_id: issue.id,
        issue_number: issue.github_number,
        error_class: e.class.name,
        error_message: e.message.to_s.truncate(200)
      )
    end

    def push_permission_comment_present?(client, project, issue)
      comments = client.recent_issue_comments(project.full_name, issue.github_number)
      comments.any? { |comment| comment.respond_to?(:body) && comment.body&.include?(PUSH_PERMISSION_COMMENT_MARKER) }
    rescue GithubClient::Error => e
      logger.warn(
        message: "github_integration.push_permission_comment_check_failed",
        issue_id: issue.id,
        issue_number: issue.github_number,
        error_class: e.class.name,
        error_message: e.message.to_s.truncate(200)
      )
      false
    end
  end
end
