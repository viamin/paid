# frozen_string_literal: true

require "rails_helper"

RSpec.describe Activities::MarkAgentRunFailedActivity do
  # @spec TEST-SUITE-011, TEST-SUITE-017
  include_context "with stable project"

  let(:activity) { described_class.new }

  describe "#execute" do
    it "marks the agent run as failed and logs the error", :aggregate_failures do
      agent_run = create(:agent_run, :running, project: project)

      expect {
        activity.execute(agent_run_id: agent_run.id, error: "Container crashed")
      }.to change(AgentRunLog, :count).by(1)

      agent_run.reload
      expect(agent_run.status).to eq("failed")
      expect(agent_run.error_message).to eq("Container crashed")
      log = agent_run.agent_run_logs.last
      expect(log.content).to include("Container crashed")
    end

    it "updates issue paid_state to failed when issue exists" do
      issue = create(:issue, :in_progress, project: project)
      agent_run = create(:agent_run, :running, project: project, issue: issue)

      activity.execute(agent_run_id: agent_run.id, error: "Timeout")

      expect(issue.reload.paid_state).to eq("failed")
    end

    it "parks a source issue for recovery when create_pr leaves a draft PR" do # @spec OPERATOR-INBOX-002M
      issue = create(:issue, :in_progress, project:)
      pull_request = create(:issue, :pull_request, project:, github_number: 72, pr_review_phase: "draft")
      agent_run = create(:agent_run, :running, project:, issue:, goal: "create_pr",
        pull_request_number: pull_request.github_number)

      activity.execute(agent_run_id: agent_run.id, error: "Container stopped")

      expect(issue.reload).to have_attributes(
        paid_state: "manual_review",
        manual_review_reason: "Draft PR #72 stopped before review readiness: Container stopped"
      )
    end

    it "parks a source issue for recovery when create_pr leaves a restarted draft PR" do # @spec OPERATOR-INBOX-002M
      issue = create(:issue, :in_progress, project:)
      pull_request = create(:issue, :pull_request, project:, github_number: 73, pr_review_phase: "restarted")
      agent_run = create(:agent_run, :running, project:, issue:, goal: "create_pr",
        pull_request_number: pull_request.github_number)

      activity.execute(agent_run_id: agent_run.id, error: "Container stopped")

      expect(issue.reload).to have_attributes(
        paid_state: "manual_review",
        manual_review_reason: "Draft PR #73 stopped before review readiness: Container stopped"
      )
    end

    it "preserves draft recovery when a replacement fails before recording the PR number" do # @spec OPERATOR-INBOX-002M
      issue = create(:issue, project:, paid_state: "manual_review",
        manual_review_reason: "Draft PR #74 stopped before review readiness: Runner stopped")
      pull_request = create(:issue, :pull_request, project:, github_number: 74, pr_review_phase: "draft")
      create(:agent_run, :retried, project:, issue:, goal: "create_pr",
        pull_request_number: pull_request.github_number)
      replacement = create(:agent_run, :running, project:, issue:, goal: "create_pr",
        pull_request_number: nil)

      activity.execute(agent_run_id: replacement.id, error: "Provisioning failed")

      expect(issue.reload).to have_attributes(
        paid_state: "manual_review",
        manual_review_reason: "Draft PR #74 stopped before review readiness: Runner stopped"
      )
    end

    # @spec ISSUE-ENHANCEMENT-021
    it "parks a transient automatic enhancement failure with durable technical provenance" do
      issue = create(:issue, :in_progress, project: project, github_updated_at: Time.current.change(usec: 0))
      agent_run = create(:agent_run, :running, :automatic, :enhance_issue_goal, project: project, issue: issue)

      allow(IssueEnhancements::StopForManualReview).to receive(:call)
      allow(RecoverTechnicalEnhancementStopJob).to receive(:set).and_return(double(perform_later: true))

      activity.execute(agent_run_id: agent_run.id, error: AgentRun::ACTIVITY_TIMEOUT_MESSAGE)

      expect(agent_run.reload.external_metadata.dig("technical_stop_recovery", "classification")).to eq("transport")
      expect(IssueEnhancements::StopForManualReview).to have_received(:call).with(
        project: project, issue: issue,
        reason: "Paid could not complete the enhancement run because its provider connection was interrupted."
      )
    end

    # @spec ISSUE-ENHANCEMENT-021
    it "preserves a consumed technical recovery claim when failure delivery is replayed" do
      issue = create(:issue, :in_progress, project:, paid_state: "manual_review",
        manual_review_reason: "Paid could not validate the enhancement agent's structured output.")
      original = create(:agent_run, :failed, :automatic, :enhance_issue_goal, project:, issue:,
        error_message: "EnhanceIssue agent produced unparseable structured output: unexpected token")
      claimed_at = 1.minute.ago.iso8601
      original.update!(external_metadata: {
        "technical_stop_recovery" => {
          "classification" => "parser", "issue_revision" => issue.github_updated_at&.iso8601,
          "attempt" => 0, "root_run_id" => original.id, "recovery_claimed_at" => claimed_at
        }
      })
      create(:agent_run, :failed, :automatic, :enhance_issue_goal, project:, issue:,
        error_message: "EnhanceIssue agent produced unparseable structured output: unexpected token")
      allow(RecoverTechnicalEnhancementStopJob).to receive(:set).and_return(double(perform_later: true))

      activity.execute(agent_run_id: original.id, error: original.error_message)

      expect(original.reload.external_metadata.dig("technical_stop_recovery", "recovery_claimed_at")).to eq(claimed_at)
      expect(IssueEnhancements::TechnicalStopRecovery.call(agent_run: original))
        .to have_attributes(outcome: :skipped, reason: :not_eligible)
      expect(AgentRun.where(project:, issue:, goal: "enhance_issue").count).to eq(2)
    end

    # @spec ISSUE-ANALYSIS-010
    it "records an issue-level analyze_issue backoff for automatic provider exhaustion failures" do
      issue = create(:issue, :in_progress, project: project)
      agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "analyze_issue", auto_pick: true)

      freeze_time do
        activity.execute(agent_run_id: agent_run.id, error: "All issue-analysis providers exhausted: claude")

        issue.reload
        expect(issue.paid_state).to eq("failed")
        expect(issue.issue_analysis_backoff_set_at).to eq(Time.current)
        expect(issue.issue_analysis_next_attempt_at).to eq(5.minutes.from_now)
      end
    end

    # @spec ISSUE-ANALYSIS-018
    it "records a distinct bounded backoff for an unexpected automatic analysis error" do
      issue = create(:issue, :in_progress, project: project)
      agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "analyze_issue", auto_pick: true)

      freeze_time do
        activity.execute(
          agent_run_id: agent_run.id,
          error: "wrong number of arguments (given 0, expected 1)",
          failure_type: "ArgumentError"
        )

        agent_run.reload
        issue.reload
        expect(agent_run.error_message).to eq("wrong number of arguments (given 0, expected 1)")
        expect(agent_run.external_metadata.fetch("issue_analysis_failure")).to eq(
          "category" => "unexpected_application_error",
          "failure_type" => "ArgumentError"
        )
        expect(issue.issue_analysis_next_attempt_at).to eq(5.minutes.from_now)
      end
    end

    # @spec ISSUE-ANALYSIS-010
    it "caps the issue-level analyze_issue backoff for repeated automatic provider exhaustion failures" do
      issue = create(:issue, :in_progress, project: project)
      12.times do
        create(:agent_run, :failed, :automatic, project: project, issue: issue,
          goal: "analyze_issue", auto_pick: true, error_message: "All issue-analysis providers exhausted: claude")
      end
      agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "analyze_issue", auto_pick: true)

      freeze_time do
        activity.execute(agent_run_id: agent_run.id, error: "All issue-analysis providers exhausted: claude")

        expect(issue.reload.issue_analysis_next_attempt_at).to eq(1.hour.from_now)
      end
    end

    # @spec ISSUE-ANALYSIS-018
    it "caps repeated unexpected automatic analysis errors without treating them as provider outages" do
      issue = create(:issue, :in_progress, project: project)
      12.times do
        run = create(:agent_run, :failed, :automatic, project: project, issue: issue,
          goal: "analyze_issue", auto_pick: true, error_message: "wrong number of arguments")
        run.update!(external_metadata: { "issue_analysis_failure" => {
          "category" => "unexpected_application_error", "failure_type" => "ArgumentError"
        } })
      end
      agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "analyze_issue", auto_pick: true)

      freeze_time do
        activity.execute(
          agent_run_id: agent_run.id,
          error: "wrong number of arguments (given 0, expected 1)",
          failure_type: "ArgumentError"
        )

        expect(issue.reload.issue_analysis_next_attempt_at).to eq(1.hour.from_now)
      end
    end

    # @spec ISSUE-ANALYSIS-010
    it "ignores prior rate_limited runs when sizing the automatic provider exhaustion backoff" do
      issue = create(:issue, :in_progress, project: project)
      # rate_limited runs are recovered in-place by StaleRunDetectorJob
      # (ISSUE-ANALYSIS-006), so they must not inflate the ISSUE-ANALYSIS-010
      # exhaustion backoff streak. Without the streak filter, a single prior
      # rate_limited run followed by one exhaustion failure would yield a
      # 10-minute delay instead of the intended 5 minutes.
      5.times do
        create(:agent_run, :rate_limited, project: project, issue: issue,
          goal: "analyze_issue", auto_pick: true)
      end
      agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "analyze_issue", auto_pick: true)

      freeze_time do
        activity.execute(agent_run_id: agent_run.id, error: "All issue-analysis providers exhausted: claude")

        # streak = 1 (only this run); multiplier = 0; delay = 5 * 2^0 = 5 minutes
        expect(issue.reload.issue_analysis_next_attempt_at).to eq(5.minutes.from_now)
      end
    end

    # @spec ISSUE-ANALYSIS-011
    it "does not record an issue-level analyze_issue backoff for manual failures" do
      issue = create(:issue, :in_progress, project: project)
      agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "analyze_issue", auto_pick: false)

      activity.execute(agent_run_id: agent_run.id, error: "All issue-analysis providers exhausted: claude")

      issue.reload
      expect(issue.issue_analysis_backoff_set_at).to be_nil
      expect(issue.issue_analysis_next_attempt_at).to be_nil
    end

    # @spec ISSUE-ANALYSIS-018
    it "does not back off a manual unexpected analysis failure" do
      issue = create(:issue, :in_progress, project: project)
      agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "analyze_issue", auto_pick: false)

      activity.execute(
        agent_run_id: agent_run.id,
        error: "wrong number of arguments (given 0, expected 1)",
        failure_type: "ArgumentError"
      )

      expect(issue.reload.issue_analysis_next_attempt_at).to be_nil
    end

    # @spec ISSUE-ENHANCEMENT-002
    it "preserves manual review after an enhancement failure" do
      issue = create(:issue, project: project, paid_state: "manual_review")
      agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "enhance_issue")

      activity.execute(agent_run_id: agent_run.id, error: "EnhanceIssueUnparseableOutput")

      expect(agent_run.reload.status).to eq("failed")
      expect(issue.reload.paid_state).to eq("manual_review")
    end

    it "sets issue paid_state to completed for review-goal runs" do
      issue = create(:issue, :in_progress, :pull_request, project: project)
      agent_run = create(:agent_run, :running, :review_goal, project: project, issue: issue)

      activity.execute(agent_run_id: agent_run.id, error: "Review failed")

      expect(issue.reload.paid_state).to eq("completed")
    end

    it "sets issue paid_state to completed when a code scanning alert resolved before the run executed" do
      # @spec GITHUB-SYNC-015
      issue = create(:issue, :in_progress, project: project,
        source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE, github_state: "closed")
      agent_run = create(:agent_run, :running, project: project, issue: issue)

      activity.execute(agent_run_id: agent_run.id, error: "Code scanning alert is no longer open")

      expect(issue.reload.paid_state).to eq("completed")
    end

    it "preserves manual_review and its reason when code scanning evidence blocks the run" do
      # @spec GITHUB-SYNC-019
      # BuildIssuePrompt#refresh_code_scanning_context parks the synthetic
      # issue in manual_review before the failure propagates; failure
      # finalization must not clear the parking and re-arm auto-pick.
      reason = "Code scanning remediation blocked: missing source evidence at analyzed commit"
      issue = create(:issue, project: project,
        source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE, github_state: "open",
        paid_state: "manual_review", manual_review_reason: reason)
      agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "create_pr")

      activity.execute(agent_run_id: agent_run.id, error: reason)

      expect(agent_run.reload.status).to eq("failed")
      issue.reload
      expect(issue.paid_state).to eq("manual_review")
      expect(issue.manual_review_reason).to eq(reason)
      expect(issue.manual_review_started_at).to be_present
    end

    it "still fails an unparked code scanning issue on unrelated run failures" do
      issue = create(:issue, :in_progress, project: project,
        source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE, github_state: "open")
      agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "create_pr")

      activity.execute(agent_run_id: agent_run.id, error: "Container crashed")

      expect(issue.reload.paid_state).to eq("failed")
    end

    it "keeps the issue in_progress for recoverable rate-limited runs" do
      issue = create(:issue, :in_progress, project: project)
      agent_run = create(:agent_run, :running, project: project, issue: issue)
      # Runner exhaustion parks the run as rate_limited with a recovery time.
      agent_run.rate_limit!(error: "All runners exhausted (will retry)", reset_at: 2.minutes.from_now)

      activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted (will retry)")

      # Must NOT flip to "failed" — that arms the re-enqueue pump and mints a
      # duplicate, superseding run while this one awaits in-place retry.
      expect(issue.reload.paid_state).to eq("in_progress")
      expect(agent_run.reload.status).to eq("rate_limited")
    end

    it "does not overwrite timeout status but updates issue state" do
      issue = create(:issue, :in_progress, project: project)
      agent_run = create(:agent_run, :running, project: project, issue: issue)
      agent_run.timeout!(error: "startup_timeout: No output received")

      activity.execute(agent_run_id: agent_run.id, error: "Activity task failed")

      agent_run.reload
      expect(agent_run.status).to eq("timeout")
      expect(agent_run.error_message).to eq("startup_timeout: No output received")
      expect(issue.reload.paid_state).to eq("failed")
    end

    it "enriches a generic analyze_issue activity timeout with the last known phase diagnostics" do
      issue = create(:issue, :in_progress, project: project)
      agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "analyze_issue")
      agent_run.record_issue_analysis_diagnostics!(
        phase_key: "analyze_issue_provider_attempt",
        phase_label: "Analyze Issue Provider Attempt",
        provider: "codex",
        attempt: 2,
        budget_seconds: 90,
        status: "running"
      )

      activity.execute(agent_run_id: agent_run.id, error: "Activity task timed out")

      agent_run.reload
      expect(agent_run.status).to eq("failed")
      expect(agent_run.error_message).to eq(
        "Activity task timed out (last known analyze_issue phase: Analyze Issue Provider Attempt · provider codex · attempt 2 · budget 90s)"
      )
    end

    # @spec FOCUSED-RUN-006
    it "increments draft_review_count for tracked failed draft followups" do
      issue = create(:issue, :pull_request, project: project, pr_review_phase: "draft", draft_review_count: 2)
      agent_run = create(:agent_run, :running, project: project, issue: issue,
        count_toward_draft_review_round: true,
        expected_draft_review_count: 2)

      activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted")

      expect(issue.reload.draft_review_count).to eq(3)
    end

    # @spec FOCUSED-RUN-006
    it "increments draft_review_count for tracked timeout draft followups" do
      issue = create(:issue, :pull_request, project: project, pr_review_phase: "draft", draft_review_count: 2)
      agent_run = create(:agent_run, :running, project: project, issue: issue,
        count_toward_draft_review_round: true,
        expected_draft_review_count: 2)
      agent_run.timeout!(error: "guardrail: time_limit")

      activity.execute(agent_run_id: agent_run.id, error: "Activity task failed")

      expect(issue.reload.draft_review_count).to eq(3)
    end

    it "does not overwrite completed status or update issue" do
      issue = create(:issue, :in_progress, project: project)
      agent_run = create(:agent_run, :running, project: project, issue: issue)
      agent_run.complete!

      activity.execute(agent_run_id: agent_run.id, error: "Activity task failed")

      agent_run.reload
      expect(agent_run.status).to eq("completed")
      expect(issue.reload.paid_state).to eq("in_progress")
    end

    it "does not overwrite cancelled status or update issue" do
      issue = create(:issue, :in_progress, project: project)
      agent_run = create(:agent_run, :cancelled, project: project, issue: issue)

      activity.execute(agent_run_id: agent_run.id, error: "Activity task failed")

      expect(agent_run.reload.status).to eq("cancelled")
      expect(issue.reload.paid_state).to eq("in_progress")
    end

    it "does not overwrite cancellation that becomes visible after taking the lock" do
      issue = create(:issue, :in_progress, project: project)
      agent_run = create(:agent_run, :running, project: project, issue: issue)
      allow(agent_run).to receive(:reload) do
        agent_run.status = "cancelled"
        agent_run.completed_at = Time.current
        agent_run
      end
      allow(AgentRun).to receive(:find).with(agent_run.id).and_return(agent_run)
      expect(agent_run).not_to receive(:fail!)

      activity.execute(agent_run_id: agent_run.id, error: "Activity task failed")

      expect(agent_run.reload.status).to eq("cancelled")
      expect(issue.reload.paid_state).to eq("in_progress")
    end

    it "enqueues ProcessRunQueueJob when status transitions to failed" do
      agent_run = create(:agent_run, :running, project: project)
      allow(ProcessRunQueueJob).to receive(:perform_later).and_call_original

      activity.execute(agent_run_id: agent_run.id, error: "Something broke")

      expect(ProcessRunQueueJob).to have_received(:perform_later)
    end

    it "enqueues ProcessRunQueueJob even when run is already finished" do
      agent_run = create(:agent_run, :running, project: project)
      agent_run.timeout!(error: "startup_timeout: No output received")
      allow(ProcessRunQueueJob).to receive(:perform_later).and_call_original

      activity.execute(agent_run_id: agent_run.id, error: "Activity task failed")

      expect(ProcessRunQueueJob).to have_received(:perform_later)
    end

    context "with auth failure detection" do
      it "enqueues GithubTokenValidationJob for auth-related errors" do
        agent_run = create(:agent_run, :running, project: project)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "Authentication failed for 'https://github.com/org/repo.git'")
        }.to have_enqueued_job(GithubTokenValidationJob).with(project.github_token.id)
      end

      it "enqueues GithubTokenValidationJob for GithubClient::AuthenticationError" do
        agent_run = create(:agent_run, :running, project: project)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "GithubClient::AuthenticationError: Invalid or expired GitHub token")
        }.to have_enqueued_job(GithubTokenValidationJob).with(project.github_token.id)
      end

      it "enqueues GithubTokenValidationJob for proxy 503 errors" do
        agent_run = create(:agent_run, :running, project: project)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "GithubProxy responded with 503: GitHub token not available")
        }.to have_enqueued_job(GithubTokenValidationJob).with(project.github_token.id)
      end

      it "does not enqueue validation for secondary rate-limit 403s" do
        agent_run = create(:agent_run, :running, project: project)

        expect {
          activity.execute(
            agent_run_id: agent_run.id,
            error: "HTTP 403: You have exceeded a secondary rate limit. Please wait a few minutes before you try again."
          )
        }.not_to have_enqueued_job(GithubTokenValidationJob)
      end

      it "does not enqueue validation for generic proxy 503s" do
        agent_run = create(:agent_run, :running, project: project)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "GithubProxy responded with 503: upstream proxy overload")
        }.not_to have_enqueued_job(GithubTokenValidationJob)
      end

      it "does not enqueue validation for non-auth errors" do
        agent_run = create(:agent_run, :running, project: project)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "Container crashed")
        }.not_to have_enqueued_job(GithubTokenValidationJob)
      end

      it "does not break the main flow when auth check raises" do
        agent_run = create(:agent_run, :running, project: project)
        allow(GithubTokens::AuthFailureChecker).to receive(:new).and_raise(StandardError, "Redis down")

        result = activity.execute(agent_run_id: agent_run.id, error: "Authentication failed")

        expect(result).to eq({ agent_run_id: agent_run.id })
        expect(agent_run.reload.status).to eq("failed")
      end

      it "handles missing github_token gracefully" do
        agent_run = create(:agent_run, :running, project: project)
        # Simulate a project whose token was deleted after the run started
        allow(project).to receive(:github_token).and_return(nil)
        allow(Project).to receive(:find).and_return(project)
        agent_run_double = agent_run
        allow(agent_run_double).to receive(:project).and_return(project)
        allow(AgentRun).to receive(:find).with(agent_run.id).and_return(agent_run_double)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "Authentication failed")
        }.not_to have_enqueued_job(GithubTokenValidationJob)
      end
    end

    it "raises ActiveRecord::RecordNotFound for invalid agent_run_id" do
      expect {
        activity.execute(agent_run_id: -1, error: "error")
      }.to raise_error(ActiveRecord::RecordNotFound)
    end

    it "sets paid_state to completed for review-goal runs" do
      issue = create(:issue, :in_progress, project: project)
      agent_run = create(:agent_run, :running, project: project, issue: issue,
        goal: "review", source_pull_request_number: 42)

      activity.execute(agent_run_id: agent_run.id, error: "Runner error")

      expect(agent_run.reload.status).to eq("failed")
      expect(issue.reload.paid_state).to eq("completed")
    end

    # @spec MANUAL-RUN-RETRY-001 MANUAL-RUN-RETRY-002 MANUAL-RUN-RETRY-003 MANUAL-RUN-RETRY-004
    context "with a failed manual run that has no issue/PR attachment (#4222)" do
      it "schedules a retry for a failed manual run with no issue/PR attachment and no observable work" do
        freeze_time do
          agent_run = create(:agent_run, :running, :manual, :with_custom_prompt, project: project, goal: "create_pr")

          expect {
            activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted: claude")
          }.to have_enqueued_job(RetryFailedManualRunJob)
            .with(agent_run.id, 1)
            .at(RetryFailedManualRunJob.retry_delay(1).from_now)

          expect(agent_run.reload.status).to eq("failed")
        end
      end

      it "does not schedule a retry when the run is attached to an issue" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, :manual, project: project, issue: issue)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted: claude")
        }.not_to have_enqueued_job(RetryFailedManualRunJob)
      end

      it "does not schedule a retry when the run is attached to a source PR" do
        agent_run = create(:agent_run, :running, :manual, :existing_pr, project: project, issue: nil, goal: "create_pr")

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted: claude")
        }.not_to have_enqueued_job(RetryFailedManualRunJob)
      end

      it "does not schedule a retry for automatic (non-manual) runs" do
        agent_run = create(:agent_run, :running, :automatic, :with_custom_prompt, project: project, goal: "create_pr")

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted: claude")
        }.not_to have_enqueued_job(RetryFailedManualRunJob)
      end

      # @spec PROJECT-READINESS-007
      it "does not schedule a retry for a bootstrap run that fails before producing output" do
        agent_run = create(:agent_run, :running, :manual, :with_custom_prompt, project: project, goal: "bootstrap_readiness")

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted: claude")
        }.not_to have_enqueued_job(RetryFailedManualRunJob)

        expect(agent_run.reload.status).to eq("failed")
      end

      it "does not schedule a retry when the project toggle is disabled" do
        project.update!(retry_failed_manual_runs: false)
        agent_run = create(:agent_run, :running, :manual, :with_custom_prompt, project: project, goal: "create_pr")

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted: claude")
        }.not_to have_enqueued_job(RetryFailedManualRunJob)

        expect(OrchestrationDecision.last.outputs["reason"]).to eq("project_retry_disabled")
      end

      it "does not schedule a retry when the run already produced a pull request" do
        agent_run = create(:agent_run, :running, :manual, :with_custom_prompt, project: project, goal: "create_pr",
          pull_request_number: 7)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "Post-publish verification failed")
        }.not_to have_enqueued_job(RetryFailedManualRunJob)
      end

      it "does not schedule a retry when the run already produced an issue" do
        agent_run = create(:agent_run, :running, :manual, :with_custom_prompt, project: project, goal: "create_issue",
          created_issue_number: 9)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "Post-publish verification failed")
        }.not_to have_enqueued_job(RetryFailedManualRunJob)
      end

      it "refuses replacement when publication retained an unpublished local commit" do
        agent_run = create(:agent_run, :running, :manual, :with_custom_prompt, project: project, goal: "create_pr",
          result_commit_sha: nil, unpublished_result_commit_sha: "a" * 40, iterations: 0, runners_attempted: [])

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "Publication lease rejected")
        }.not_to change(AgentRun, :count)
        expect(ActiveJob::Base.queue_adapter.enqueued_jobs.none? { |job| job[:job] == RetryFailedManualRunJob }).to be(true)

        expect(agent_run.reload).to have_attributes(
          status: "failed",
          error_message: "Publication lease rejected",
          result_commit_sha: nil,
          unpublished_result_commit_sha: "a" * 40
        )
        expect(agent_run.manual_retry_attempt).to eq(0)
        expect(OrchestrationDecision.last.outputs["reason"]).to eq("implementation_work_produced")
      end

      it "does not schedule a retry when the run already performed iterations" do
        agent_run = create(:agent_run, :running, :manual, :with_custom_prompt, project: project, goal: "create_pr",
          iterations: 3)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "Container crashed mid-run")
        }.not_to have_enqueued_job(RetryFailedManualRunJob)
      end

      # @spec MANUAL-RUN-RETRY-003
      it "does not schedule a retry when a timed-out main-agent attempt produced output" do
        agent_run = create(:agent_run, :running, :manual, :with_custom_prompt, project: project, goal: "create_pr",
          iterations: 0, runners_attempted: [
            { "runner" => "codex", "success" => false, "error_type" => "timeout", "output_chars" => 250 }
          ])

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "Agent timed out")
        }.not_to have_enqueued_job(RetryFailedManualRunJob)
      end

      it "does not schedule a retry for a recoverable rate-limited run (StaleRunDetectorJob owns that recovery)" do
        agent_run = create(:agent_run, :running, :manual, :with_custom_prompt, project: project, goal: "create_pr")
        agent_run.rate_limit!(error: "All runners exhausted (will retry)", reset_at: 2.minutes.from_now)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted (will retry)")
        }.not_to have_enqueued_job(RetryFailedManualRunJob)
      end

      it "stops scheduling once the retry cap is reached" do
        agent_run = create(:agent_run, :running, :manual, :with_custom_prompt, project: project, goal: "create_pr",
          external_metadata: { AgentRun::MANUAL_RETRY_ATTEMPT_METADATA_KEY => AgentRun::MAX_MANUAL_RETRY_ATTEMPTS })

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted: claude")
        }.not_to have_enqueued_job(RetryFailedManualRunJob)
      end

      it "schedules the next attempt number for a run already partway through a retry chain" do
        agent_run = create(:agent_run, :running, :manual, :with_custom_prompt, project: project, goal: "create_pr",
          external_metadata: { AgentRun::MANUAL_RETRY_ATTEMPT_METADATA_KEY => 1 })

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted: claude")
        }.to have_enqueued_job(RetryFailedManualRunJob).with(agent_run.id, 2)
      end

      it "schedules a retry for issue-less create_feature, create_issue, and lid_planning goals" do
        %w[create_feature create_issue lid_planning].each do |goal|
          agent_run = create(:agent_run, :running, :manual, :with_custom_prompt, project: project, goal: goal)

          expect {
            activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted: claude")
          }.to have_enqueued_job(RetryFailedManualRunJob).with(agent_run.id, 1)
        end
      end
    end

    # @spec MANUAL-RUN-RETRY-010 AGENT-RETRY-019 EAGER-QUEUE-019
    context "with a failed manual issue implementation" do
      it "schedules bounded recovery independently of disabled auto-pick" do
        project.update!(auto_pick_enabled: false, retry_failed_manual_runs: true)
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue,
          goal: "create_pr", trigger_type: "manual", auto_pick: false)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "Runner unavailable")
        }.to have_enqueued_job(RetryFailedManualIssueCreatePrJob).with(agent_run.id, 1)

        expect(OrchestrationDecision.last.context).to include("decision_status" => "scheduled")
      end
    end

    context "with a GitHub App push-permission rejection" do
      let(:client) { instance_double(GithubClient) }

      let(:rejection_error) do
        "Push failed: Command exited with code 1 — ! [remote rejected] " \
          "paid/2368-branch -> paid/2368-branch (refusing to allow a GitHub App " \
          "to create or update workflow `.github/workflows/mutation.yml` without " \
          "`workflows` permission)"
      end

      before do
        allow(GithubClient).to receive(:new).and_return(client)
        allow(client).to receive(:recent_issue_comments).and_return([])
        allow(client).to receive(:add_comment)
      end

      it "abandons the issue so it is not re-picked into an infinite loop" do
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "create_pr")

        activity.execute(agent_run_id: agent_run.id, error: rejection_error)

        expect(agent_run.reload.status).to eq("failed")
        issue.reload
        expect(issue.paid_state).to eq("failed")
        expect(issue.runner_retry_abandoned?).to be(true)
        expect(issue.push_permission_abandoned?).to be(true)
      end

      it "excludes the issue from the auto-pick candidate source" do
        project.update!(auto_pick_enabled: true)
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "create_pr")

        activity.execute(agent_run_id: agent_run.id, error: rejection_error)

        eligible = Automation::Strategies::AutoPick::DefaultCandidateSource
          .eligible_scope(project).where(id: issue.id).exists?
        expect(eligible).to be(false)
      end

      it "posts a comment explaining the actionable cause" do
        issue = create(:issue, :in_progress, project: project, github_number: 2368)
        agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "create_pr")

        activity.execute(agent_run_id: agent_run.id, error: rejection_error)

        expect(client).to have_received(:add_comment) do |_repo, number, body|
          expect(number).to eq(2368)
          expect(body).to include("Push blocked: missing GitHub App permission")
          expect(body).to include("workflows")
        end
      end

      it "does not post a duplicate comment when one already exists" do
        existing = double(body: "<!-- paid: push-permission-rejection --> earlier")
        allow(client).to receive(:recent_issue_comments).and_return([ existing ])
        issue = create(:issue, :in_progress, project: project, github_number: 2368)
        agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "create_pr")

        activity.execute(agent_run_id: agent_run.id, error: rejection_error)

        expect(client).not_to have_received(:add_comment)
        expect(issue.reload.push_permission_abandoned?).to be(true)
      end

      it "does not abandon review-goal runs (they don't loop)" do
        issue = create(:issue, :in_progress, :pull_request, project: project)
        agent_run = create(:agent_run, :running, :review_goal, project: project, issue: issue)

        activity.execute(agent_run_id: agent_run.id, error: rejection_error)

        expect(issue.reload.paid_state).to eq("completed")
        expect(issue.push_permission_abandoned?).to be(false)
      end

      it "still marks the run failed and keeps bookkeeping intact when comment posting fails" do
        allow(client).to receive(:add_comment).and_raise(GithubClient::Error, "API error")
        issue = create(:issue, :in_progress, project: project)
        agent_run = create(:agent_run, :running, project: project, issue: issue, goal: "create_pr")

        result = activity.execute(agent_run_id: agent_run.id, error: rejection_error)

        expect(result).to eq({ agent_run_id: agent_run.id })
        expect(agent_run.reload.status).to eq("failed")
        expect(issue.reload.push_permission_abandoned?).to be(true)
      end
    end

    # @spec PARTIAL-CLOSEOUT-056 AGENT-RETRY-005
    context "with a failed report-only acceptance audit (#4992)" do
      let(:account) { create(:account) }
      let(:owner) { create(:user, account: account) }
      let(:audit_project) { create(:project, account: account, created_by: owner, auto_pick_enabled: true) }

      def audit_issue_with_run
        issue = create(:issue, project: audit_project, github_state: "open", paid_state: "completed")
        create(:issue, :pull_request, project: audit_project, parent_issue: issue, github_number: 12,
          github_state: "closed", pr_review_phase: "merged")
        request = Issues::RequestAcceptanceAudit.call(issue: issue, actor: owner, origin: :automatic)
        request.agent_run.update!(status: "running")
        [ issue, request.agent_run ]
      end

      it "schedules one bounded delayed retry through the shared retry mechanism" do
        _issue, agent_run = audit_issue_with_run

        freeze_time do
          expect {
            activity.execute(agent_run_id: agent_run.id,
              error: "Partial closeout assessment transport failed. Retry after runner recovery.")
          }.to have_enqueued_job(AcceptanceAuditRetryJob)
            .with(agent_run.id, 2)
            .at(AcceptanceAuditRetryJob.retry_delay(2).from_now)
        end
      end

      it "does not schedule an acceptance-audit retry for an ordinary issue run" do
        issue = create(:issue, :in_progress, project: audit_project)
        agent_run = create(:agent_run, :running, project: audit_project, issue: issue)

        expect {
          activity.execute(agent_run_id: agent_run.id, error: "All runners exhausted: claude")
        }.not_to have_enqueued_job(AcceptanceAuditRetryJob)
      end

      it "records a durable skip reason instead of scheduling a retry for a deterministic failure" do
        _issue, agent_run = audit_issue_with_run

        expect {
          activity.execute(agent_run_id: agent_run.id,
            error: "Partial closeout assessment could not authenticate with the configured runner. Reconnect its credential and retry.")
        }.not_to have_enqueued_job(AcceptanceAuditRetryJob)

        decision = OrchestrationDecision.where(agent_run: agent_run, actor: "acceptance_audit_auto_retry").last
        expect(decision).to be_present
        expect(decision.decision_type).to eq("acceptance_audit_auto_retry")
        expect(decision.inputs).to include("reason" => "non_transient_failure")
      end

      it "records retry exhaustion durably when the source revision's budget is spent" do
        issue, agent_run = audit_issue_with_run
        agent_run.update!(status: "failed", completed_at: 2.hours.ago,
          error_message: "Partial closeout assessment transport failed.")
        2.times do
          request = Issues::RequestAcceptanceAudit.call(issue: issue, actor: owner)
          request.agent_run.update!(status: "failed", completed_at: 2.hours.ago,
            error_message: "Partial closeout assessment transport failed.")
        end
        newest = issue.agent_runs.order(:id).last
        newest.update!(status: "running", completed_at: nil)

        expect {
          activity.execute(agent_run_id: newest.id,
            error: "Partial closeout assessment transport failed. Retry after runner recovery.")
        }.not_to have_enqueued_job(AcceptanceAuditRetryJob)

        decision = OrchestrationDecision.where(agent_run: newest, actor: "acceptance_audit_auto_retry").last
        expect(decision).to be_present
        expect(decision.inputs).to include("reason" => "retry_budget_exhausted")
      end
    end
  end
end
