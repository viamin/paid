# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Activities::MarkEscalatedActivity do
  # Records automatic-run token usage against the pull request, the way the
  # scanner and the quality gate measure the PR's token budget.
  def create_automatic_token_usage!(tokens, issue:)
    create(:agent_run,
      project: issue.project,
      issue: issue,
      goal: "create_pr",
      trigger_type: "automatic",
      source_pull_request_number: issue.github_number,
      tokens_input: tokens,
      status: "completed")
  end

  def create_operational_failures!(issue, count: 3)
    # The operational-failure re-validation gate now keys off the persisted
    # scan-confirmation count (downtime-immune), not a wall-clock window.
    issue.update!(stuck_confirmation_count: Activities::ScanPaidPrsActivity::REQUIRED_STUCK_CONFIRMATIONS)
    count.times do |i|
      run_at = (4.hours + i.minutes + 1.minute).ago

      # Use a non-transient operational failure (Clone failed) so the breaker
      # recognizes these as escalation-worthy. "All providers exhausted" is
      # a transient outage that no longer triggers escalation.
      create(:agent_run, :failed,
        project: issue.project,
        issue: issue,
        goal: "create_pr",
        trigger_type: "automatic",
        source_pull_request_number: issue.github_number,
        error_message: "Clone failed: could not resolve host api.github.com",
        created_at: run_at,
        started_at: run_at,
        completed_at: run_at)
    end
  end

  # Stubs the GitHub API calls that
  # {PullRequests::BlockedOnlyOnApproval} makes when re-validating an
  # awaiting_approval escalation. Defaults reflect "green PR, blocked only
  # on approval" so the activity takes the escalate branch. Tests that want
  # a non-approval blocker should override individual stubs.
  def stub_blocked_only_on_approval_check!(issue:, pr_data: nil, checks: nil, reviews: [], threads: [], commit_date: 2.hours.ago, issue_comments: [])
    sha = "abc123"
    pr_data ||= OpenStruct.new(
      head: OpenStruct.new(sha: sha, repo: OpenStruct.new(fork: false)),
      mergeable: true,
      draft: false,
      number: issue.github_number,
      state: "open",
      user: OpenStruct.new(login: "someone-else")
    )
    checks ||= [ { name: "ci", conclusion: "success" } ]

    allow(github_client).to receive(:pull_request)
      .with(issue.project.full_name, issue.github_number)
      .and_return(pr_data)
    allow(github_client).to receive(:check_runs_for_ref)
      .with(issue.project.full_name, sha)
      .and_return(checks)
    allow(github_client).to receive(:workflow_runs_for_sha)
      .with(issue.project.full_name, sha)
      .and_return([])
    allow(github_client).to receive(:pull_request_reviews)
      .with(issue.project.full_name, issue.github_number)
      .and_return(reviews)
    allow(github_client).to receive(:review_threads)
      .with(issue.project.full_name, issue.github_number)
      .and_return(threads)
    allow(github_client).to receive(:commit)
      .with(issue.project.full_name, sha)
      .and_return(OpenStruct.new(
        commit: OpenStruct.new(committer: OpenStruct.new(date: commit_date))
      ))
    allow(github_client).to receive(:issue_comments)
      .with(issue.project.full_name, issue.github_number)
      .and_return(issue_comments)
  end

  # OpenStruct tree matching what the GitHub GraphQL `review_threads` call
  # returns through the ReviewProvider adapter: an unresolved thread with
  # one inline comment from a trusted reviewer.
  def unresolved_review_thread
    OpenStruct.new(
      id: "thread-1",
      is_resolved: false,
      comments: [
        OpenStruct.new(
          author: "viamin",
          body: "Why this?",
          path: "app/foo.rb",
          line: 42,
          created_at: Time.current,
          commit_id: "abc123"
        )
      ]
    )
  end

  def configure_awaiting_approval_project!(issue)
    issue.project.update!(
      auto_merge_mode: "all",
      owner_reviewer_login: "viamin",
      allowed_github_usernames: [ "viamin" ]
    )
    issue.project.reload_automation_configuration
  end

  let(:activity) { described_class.new }
  let(:github_client) { instance_double(GithubClient) }
  let(:ensure_labels_result) do
    instance_double(Projects::EnsureStandardLabels::Result, any_errors?: false, errors: [])
  end

  before do
    allow(GithubClient).to receive(:new).and_return(github_client)
    allow(Projects::EnsureStandardLabels).to receive(:call).and_return(ensure_labels_result)
    allow(github_client).to receive(:add_comment)
    allow(github_client).to receive(:remove_label_from_issue)
    allow(github_client).to receive(:recent_issue_comments).and_return([])
  end

  describe "#failure_streak_still_holds?", :no_db do
    let(:project) { instance_double(Project, pr_escalation_limits_suspended?: false, max_pr_followup_runs: 3) }
    let(:issue) { instance_double(Issue, pr_review_phase: "ready") }
    let(:head_updated_at) { Time.zone.parse("2026-05-15 12:00:00") }

    # @spec PR-ESCALATION-032
    it "does not restore a stale escalation after progress resets its streak" do
      progress = instance_double(PullRequests::ProgressState::Result,
        consecutive_unsuccessful_automatic_runs: 0,
        last_meaningful_progress_at: head_updated_at,
        last_meaningful_progress_run_id: 99)
      allow(PullRequests::ProgressState).to receive(:call).with(
        project:,
        issue:,
        current_head_sha: "current-head",
        require_current_head_review: true
      ).and_return(progress)

      expect(activity.send(:failure_streak_still_holds?, project, issue,
        current_head_sha: "current-head")).to be(false)
    end

    it "keeps the escalation when the current streak remains at the limit" do
      progress = instance_double(PullRequests::ProgressState::Result,
        consecutive_unsuccessful_automatic_runs: 3,
        last_meaningful_progress_at: nil,
        last_meaningful_progress_run_id: nil)
      allow(PullRequests::ProgressState).to receive(:call).with(
        project:,
        issue:,
        current_head_sha: "current-head",
        require_current_head_review: true
      ).and_return(progress)

      expect(activity.send(:failure_streak_still_holds?, project, issue,
        current_head_sha: "current-head")).to be(true)
    end

    it "keeps the escalation when governing head evidence is unavailable" do
      expect(activity.send(:failure_streak_still_holds?, project, issue,
        current_head_sha: nil)).to be(true)
    end

    it "keeps the escalation when an empty streak has no durable recovery evidence" do
      progress = instance_double(PullRequests::ProgressState::Result,
        consecutive_unsuccessful_automatic_runs: 0,
        last_meaningful_progress_at: nil,
        last_meaningful_progress_run_id: nil)
      allow(PullRequests::ProgressState).to receive(:call).and_return(progress)

      expect(activity.send(:failure_streak_still_holds?, project, issue,
        current_head_sha: "current-head")).to be(true)
    end
  end

  describe "#default_reason", :no_db do
    let(:project) { double(max_draft_review_rounds: 4, max_pr_followup_runs: 3) }

    it "uses the draft-phase limit for draft PRs" do
      issue = double(draft_phase?: true)

      reason = activity.send(:default_reason, project, issue)

      expect(reason).to include("(4 consecutive unsuccessful runs)")
    end

    it "uses the ready-phase limit for non-draft PRs" do
      issue = double(draft_phase?: false)

      reason = activity.send(:default_reason, project, issue)

      expect(reason).to include("(3 consecutive unsuccessful runs)")
    end
  end

  describe "#execute" do
    context "when issue exists" do
      let(:issue) do
        create(:issue, :pull_request,
          pr_review_phase: "draft",
          draft_review_count: 3)
      end

      before do
        allow(github_client).to receive(:add_labels_to_issue)
      end

      # @spec PR-ESCALATION-028
      it "rejects queued token and ready follow-up escalations after suspension is enabled" do
        issue.project.update!(pr_escalation_limits_suspended_until: 1.week.from_now)
        issue.update!(pr_review_phase: "ready")

        %w[pr_auto_continue_token_limit failure_streak].each do |reason_key|
          expect(activity.execute(issue_id: issue.id, reason_key: reason_key)).to include(updated: false)
          expect(issue.reload.pr_review_phase).to eq("ready")
        end
        expect(github_client).not_to have_received(:add_labels_to_issue)
      end

      # @spec PR-ESCALATION-028
      it "preserves draft escalation while ready follow-up limits are suspended" do
        issue.project.update!(pr_escalation_limits_suspended_until: 1.week.from_now)

        expect(activity.execute(issue_id: issue.id, reason_key: "failure_streak")).to include(updated: true)
        expect(issue.reload.pr_review_phase).to eq("escalated")
      end

      # @spec PR-ESCALATION-033
      it "records the scanned head as the escalation revision" do
        issue.update!(last_scanned_head_sha: "a" * 40)

        activity.execute(issue_id: issue.id)

        expect(issue.reload).to have_attributes(
          pr_review_phase: "escalated",
          pr_escalation_head_sha: "a" * 40
        )
      end

      it "preserves the escalation hold without posting a comment in quiet mode" do
        # @spec QUIET-MODE-002
        issue.project.update!(quiet_mode: true)

        activity.execute(issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("escalated")
        expect(github_client).not_to have_received(:add_comment)
      end

      # @spec PR-ESCALATION-002
      it "does not set the operator's auto-continue pause" do
        activity.execute(issue_id: issue.id)

        expect(issue.reload.auto_continue_paused).to be(false)
      end

      # @spec PR-ESCALATION-004
      it "leaves automatic runs already queued for the pull request in the queue" do
        queued_run = create(:agent_run,
          project: issue.project,
          issue: issue,
          source_pull_request_number: issue.github_number,
          goal: "create_pr",
          trigger_type: "automatic",
          status: "queued")

        activity.execute(issue_id: issue.id)

        expect(queued_run.reload.status).to eq("queued")
      end

      it "stores the default escalation reason as a failure streak" do
        activity.execute(issue_id: issue.id)

        expect(issue.reload.pr_escalation_reason).to eq("failure_streak")
      end

      # @spec PR-ESCALATION-032
      it "does not treat a completed current-head create_pr run as review recovery" do
        issue.project.update!(max_pr_followup_runs: 1)
        issue.update!(pr_review_phase: "ready")
        create(:agent_run, :completed,
          project: issue.project,
          issue: issue,
          goal: "create_pr",
          trigger_type: "automatic",
          source_pull_request_number: issue.github_number,
          result_commit_sha: "current-head",
          completed_at: 2.hours.ago)

        result = activity.execute(
          issue_id: issue.id,
          reason_key: "failure_streak",
          current_head_sha: "current-head"
        )

        expect(result).to eq(updated: true)
        expect(issue.reload.pr_review_phase).to eq("escalated")
      end

      it "stores operational escalation reasons separately" do
        create_operational_failures!(issue)

        activity.execute(
          issue_id: issue.id,
          reason: "No meaningful progress for 3 hours after 3 consecutive provider/infrastructure failures"
        )

        expect(issue.reload.pr_escalation_reason).to eq("operational_failures")
      end

      it "stores review-goal retry limit escalations separately" do
        activity.execute(
          issue_id: issue.id,
          reason: "Review-goal retry budget exhausted with no meaningful progress for 3 hours (3 consecutive failures)"
        )

        expect(issue.reload.pr_escalation_reason).to eq("review_goal_retry_limit")
      end

      # @spec FOCUSED-RUN-007
      it "stores PR token-limit escalations separately" do
        create_automatic_token_usage!(50_000_000, issue:)

        activity.execute(
          issue_id: issue.id,
          reason_key: "pr_auto_continue_token_limit",
          reason: "PR auto-continue token limit reached (50000000/50000000 recorded tokens)"
        )

        expect(issue.reload.pr_escalation_reason).to eq("pr_auto_continue_token_limit")
      end

      # @spec PR-ESCALATION-026
      it "stores awaiting_approval escalations separately" do
        issue.update!(pr_review_phase: "ready", awaiting_approval_since: 2.days.ago)
        configure_awaiting_approval_project!(issue)
        stub_blocked_only_on_approval_check!(issue: issue)

        activity.execute(
          issue_id: issue.id,
          reason_key: "awaiting_approval",
          reason: "This PR has been green and waiting only for owner approval for more than 24 hours"
        )

        expect(issue.reload.pr_escalation_reason).to eq("awaiting_approval")
      end

      # @spec PR-ESCALATION-026
      it "names re-approval as the remedy for awaiting_approval escalations" do
        issue.update!(pr_review_phase: "ready", awaiting_approval_since: 2.days.ago)
        configure_awaiting_approval_project!(issue)
        stub_blocked_only_on_approval_check!(issue: issue)

        activity.execute(
          issue_id: issue.id,
          reason_key: "awaiting_approval",
          reason: "This PR has been green and waiting only for owner approval for more than 24 hours"
        )

        expect(github_client).to have_received(:add_comment)
          .with(anything, anything, a_string_including("waiting only for owner approval"))
        expect(github_client).to have_received(:add_comment)
          .with(anything, anything, a_string_including("Approve (or re-approve)"))
        expect(github_client).not_to have_received(:add_comment)
          .with(anything, anything, a_string_including("Convert to draft"))
        expect(github_client).not_to have_received(:add_comment)
          .with(anything, anything, a_string_including("Remove the `paid-escalated` label"))
      end

      # @spec PR-ESCALATION-025
      it "consumes the approval-wait stamp when escalating" do
        issue.update!(pr_review_phase: "ready", awaiting_approval_since: 2.days.ago)
        configure_awaiting_approval_project!(issue)
        stub_blocked_only_on_approval_check!(issue: issue)

        activity.execute(
          issue_id: issue.id,
          reason_key: "awaiting_approval",
          reason: "This PR has been green and waiting only for owner approval for more than 24 hours"
        )

        expect(issue.reload.awaiting_approval_since).to be_nil
      end

      # @spec PR-ESCALATION-027
      it "skips a stale awaiting_approval escalation when the PR has left the ready phase" do
        issue.update!(pr_review_phase: "merged", github_state: "closed", awaiting_approval_since: 2.days.ago)

        result = activity.execute(
          issue_id: issue.id,
          reason_key: "awaiting_approval",
          reason: "This PR has been green and waiting only for owner approval for more than 24 hours"
        )

        expect(result).to eq(updated: false)
        expect(issue.reload.pr_review_phase).to eq("merged")
        expect(issue.reload.pr_escalation_reason).to be_nil
        expect(github_client).not_to have_received(:add_labels_to_issue)
        expect(github_client).not_to have_received(:add_comment)
      end

      # @spec PR-ESCALATION-027
      it "skips an awaiting_approval escalation when CI started failing in the race window" do
        issue.update!(pr_review_phase: "ready", awaiting_approval_since: 2.days.ago)
        configure_awaiting_approval_project!(issue)
        stub_blocked_only_on_approval_check!(
          issue: issue,
          checks: [ { name: "ci", conclusion: "failure" } ]
        )

        result = activity.execute(
          issue_id: issue.id,
          reason_key: "awaiting_approval",
          reason: "This PR has been green and waiting only for owner approval for more than 24 hours"
        )

        expect(result).to eq(updated: false)
        expect(issue.reload.pr_review_phase).to eq("ready")
        expect(issue.reload.pr_escalation_reason).to be_nil
        expect(github_client).not_to have_received(:add_labels_to_issue)
        expect(github_client).not_to have_received(:add_comment)
      end

      # @spec PR-ESCALATION-027
      it "skips an awaiting_approval escalation when the PR picked up new review feedback" do
        issue.update!(pr_review_phase: "ready", awaiting_approval_since: 2.days.ago)
        configure_awaiting_approval_project!(issue)
        stub_blocked_only_on_approval_check!(
          issue: issue,
          reviews: [
            { id: 1, user_login: "viamin", state: "CHANGES_REQUESTED",
              body: "Fix this", submitted_at: Time.current }
          ]
        )

        result = activity.execute(
          issue_id: issue.id,
          reason_key: "awaiting_approval",
          reason: "This PR has been green and waiting only for owner approval for more than 24 hours"
        )

        expect(result).to eq(updated: false)
        expect(issue.reload.pr_review_phase).to eq("ready")
        expect(issue.reload.pr_escalation_reason).to be_nil
        expect(github_client).not_to have_received(:add_labels_to_issue)
        expect(github_client).not_to have_received(:add_comment)
      end

      # @spec PR-ESCALATION-027
      it "skips an awaiting_approval escalation when an unresolved review thread appears" do
        issue.update!(pr_review_phase: "ready", awaiting_approval_since: 2.days.ago)
        configure_awaiting_approval_project!(issue)
        thread = unresolved_review_thread
        stub_blocked_only_on_approval_check!(issue: issue, threads: [ thread ])

        result = activity.execute(
          issue_id: issue.id,
          reason_key: "awaiting_approval",
          reason: "This PR has been green and waiting only for owner approval for more than 24 hours"
        )

        expect(result).to eq(updated: false)
        expect(issue.reload.pr_review_phase).to eq("ready")
        expect(issue.reload.pr_escalation_reason).to be_nil
        expect(github_client).not_to have_received(:add_labels_to_issue)
        expect(github_client).not_to have_received(:add_comment)
      end

      # @spec PR-ESCALATION-027
      it "skips an awaiting_approval escalation when the paid-skip-auto-merge label appears" do
        issue.update!(pr_review_phase: "ready", awaiting_approval_since: 2.days.ago,
          labels: [ "paid-automation", Automation::Strategies::AutoMerge::SKIP_AUTO_MERGE_LABEL ])
        configure_awaiting_approval_project!(issue)

        result = activity.execute(
          issue_id: issue.id,
          reason_key: "awaiting_approval",
          reason: "This PR has been green and waiting only for owner approval for more than 24 hours"
        )

        expect(result).to eq(updated: false)
        expect(issue.reload.pr_review_phase).to eq("ready")
        expect(issue.reload.pr_escalation_reason).to be_nil
        expect(github_client).not_to have_received(:add_labels_to_issue)
        expect(github_client).not_to have_received(:add_comment)
      end

      # @spec PR-ESCALATION-027
      it "skips an awaiting_approval escalation when auto-merge was disabled in the race window" do
        issue.update!(pr_review_phase: "ready", awaiting_approval_since: 2.days.ago)
        issue.project.update!(auto_merge_mode: "off")

        result = activity.execute(
          issue_id: issue.id,
          reason_key: "awaiting_approval",
          reason: "This PR has been green and waiting only for owner approval for more than 24 hours"
        )

        expect(result).to eq(updated: false)
        expect(issue.reload.pr_review_phase).to eq("ready")
        expect(issue.reload.pr_escalation_reason).to be_nil
        expect(github_client).not_to have_received(:add_labels_to_issue)
        expect(github_client).not_to have_received(:add_comment)
      end

      # @spec PR-ESCALATION-024 @spec PR-ESCALATION-027
      it "skips an awaiting_approval escalation when the ceiling was disabled in the race window" do
        issue.update!(pr_review_phase: "ready", awaiting_approval_since: 2.days.ago)
        configure_awaiting_approval_project!(issue)
        issue.project.update!(pr_approval_escalation_hours: 0)

        result = activity.execute(
          issue_id: issue.id,
          reason_key: "awaiting_approval",
          reason: "This PR has been green and waiting only for owner approval for more than 24 hours"
        )

        expect(result).to eq(updated: false)
        expect(issue.reload.pr_review_phase).to eq("ready")
        expect(issue.reload.pr_escalation_reason).to be_nil
        expect(github_client).not_to have_received(:add_labels_to_issue)
        expect(github_client).not_to have_received(:add_comment)
      end

      # @spec PR-ESCALATION-024 @spec PR-ESCALATION-027
      it "skips an awaiting_approval escalation when the ceiling was raised above the current wait" do
        issue.update!(pr_review_phase: "ready", awaiting_approval_since: 2.days.ago)
        configure_awaiting_approval_project!(issue)
        issue.project.update!(pr_approval_escalation_hours: 72)

        result = activity.execute(
          issue_id: issue.id,
          reason_key: "awaiting_approval",
          reason: "This PR has been green and waiting only for owner approval for more than 24 hours"
        )

        expect(result).to eq(updated: false)
        expect(issue.reload.pr_review_phase).to eq("ready")
        expect(issue.reload.pr_escalation_reason).to be_nil
        expect(github_client).not_to have_received(:add_labels_to_issue)
        expect(github_client).not_to have_received(:add_comment)
      end

      # @spec PR-ESCALATION-027
      it "skips an awaiting_approval escalation when GitHub API verification fails" do
        issue.update!(pr_review_phase: "ready", awaiting_approval_since: 2.days.ago)
        configure_awaiting_approval_project!(issue)
        allow(github_client).to receive(:pull_request)
          .and_raise(GithubClient::Error, "transient")

        result = activity.execute(
          issue_id: issue.id,
          reason_key: "awaiting_approval",
          reason: "This PR has been green and waiting only for owner approval for more than 24 hours"
        )

        expect(result).to eq(updated: false)
        expect(issue.reload.pr_review_phase).to eq("ready")
        expect(issue.reload.pr_escalation_reason).to be_nil
        expect(github_client).not_to have_received(:add_labels_to_issue)
        expect(github_client).not_to have_received(:add_comment)
      end

      it "persists the explicit reason key when provided" do
        create_operational_failures!(issue)

        activity.execute(
          issue_id: issue.id,
          reason_key: "operational_failures",
          reason: "anything human-facing"
        )

        expect(issue.reload.pr_escalation_reason).to eq("operational_failures")
      end

      it "persists the escalation state with a single issue update" do
        create_operational_failures!(issue)
        allow(Issue).to receive(:find_by).with(id: issue.id).and_return(issue)
        expect(issue).to receive(:update!).once.and_call_original

        activity.execute(
          issue_id: issue.id,
          reason_key: "operational_failures",
          reason: "anything human-facing"
        )
      end

      it "prefers the explicit reason key over the human-facing reason text" do
        activity.execute(
          issue_id: issue.id,
          reason_key: "review_goal_retry_limit",
          reason: "No meaningful progress for 3 hours after 3 consecutive provider/infrastructure failures"
        )

        expect(issue.reload.pr_escalation_reason).to eq("review_goal_retry_limit")
      end

      it "falls back to inferring from text when the reason key is unrecognized" do
        create_operational_failures!(issue)

        activity.execute(
          issue_id: issue.id,
          reason_key: "bogus_key",
          reason: "No meaningful progress for 3 hours after 3 consecutive provider/infrastructure failures"
        )

        expect(issue.reload.pr_escalation_reason).to eq("operational_failures")
      end

      it "adds the paid-escalated label" do
        activity.execute(issue_id: issue.id)

        expect(github_client).to have_received(:add_labels_to_issue)
          .with(issue.project.full_name, issue.github_number, [ described_class::PAID_ESCALATED_LABEL ])
      end

      it "keeps the local labels aligned with the escalated phase" do
        activity.execute(issue_id: issue.id)

        expect(issue.reload.labels).to include(described_class::PAID_ESCALATED_LABEL)
      end

      it "posts an escalation comment" do
        activity.execute(issue_id: issue.id)

        expect(github_client).to have_received(:add_comment)
          .with(issue.project.full_name, issue.github_number, a_string_including("Escalation Note"))
      end

      it "includes the unified default reason when no reason is provided" do
        activity.execute(issue_id: issue.id)

        expect(github_client).to have_received(:add_comment)
          .with(anything, anything, a_string_including("automatic PR failure limit"))
      end

      it "uses the draft-phase limit in the fallback reason for draft-originated escalations" do
        activity.execute(issue_id: issue.id)

        expect(github_client).to have_received(:add_comment)
          .with(anything, anything, a_string_including("(#{issue.project.max_draft_review_rounds} consecutive unsuccessful runs)"))
      end

      it "uses the ready-phase limit in the fallback reason outside draft" do
        issue.update!(pr_review_phase: "ready")

        activity.execute(issue_id: issue.id)

        expect(github_client).to have_received(:add_comment)
          .with(anything, anything, a_string_including("(#{issue.project.max_pr_followup_runs} consecutive unsuccessful runs)"))
      end

      it "includes resolution instructions in the escalation comment" do
        activity.execute(issue_id: issue.id)

        expect(github_client).to have_received(:add_comment)
          .with(anything, anything, a_string_including("**How to resolve:**"))
      end

      it "mentions the owner in the escalation comment" do
        issue.project.update!(owner_reviewer_login: "viamin")

        activity.execute(issue_id: issue.id)

        expect(github_client).to have_received(:add_comment)
          .with(anything, anything, a_string_including("@viamin"))
      end

      it "includes the remove-label instruction" do
        activity.execute(issue_id: issue.id)

        expect(github_client).to have_received(:add_comment)
          .with(anything, anything, a_string_including("Remove the `paid-escalated` label"))
      end

      it "adds token-cap-specific recovery guidance for PR token-limit escalations" do
        create_automatic_token_usage!(50_000_000, issue:)

        activity.execute(
          issue_id: issue.id,
          reason_key: "pr_auto_continue_token_limit",
          reason: "PR auto-continue token limit reached (50000000/50000000 recorded tokens)"
        )

        expect(github_client).to have_received(:add_comment)
          .with(anything, anything, a_string_including("Raise `Max PR Auto-Continue Tokens`"))
        expect(github_client).to have_received(:add_comment)
          .with(anything, anything, a_string_including("after raising the limit"))
        expect(github_client).not_to have_received(:add_comment)
          .with(anything, anything, a_string_including("Convert to draft"))
      end

      it "includes the hidden comment marker for future identification" do
        activity.execute(issue_id: issue.id)

        expect(github_client).to have_received(:add_comment)
          .with(anything, anything, a_string_including("<!-- paid:escalation-note -->"))
      end

      it "uses a custom reason when provided" do
        activity.execute(issue_id: issue.id, reason: "Draft review limit reached")

        expect(github_client).to have_received(:add_comment)
          .with(anything, anything, a_string_including("Draft review limit reached"))
      end

      it "skips posting when an escalation comment already exists" do
        existing = OpenStruct.new(body: "<!-- paid:escalation-note -->\n**Escalation Note**")
        allow(github_client).to receive(:recent_issue_comments).and_return([ existing ])

        activity.execute(issue_id: issue.id)

        expect(github_client).not_to have_received(:add_comment)
      end

      it "returns updated: true" do
        result = activity.execute(issue_id: issue.id)

        expect(result[:updated]).to be true
      end

      it "records an escalation decision event" do
        expect {
          activity.execute(issue_id: issue.id, reason: "Draft review limit reached")
        }.to change(OrchestrationDecision, :count).by(1)

        event = OrchestrationDecision.last
        expect(event.decision_type).to eq("escalate")
        expect(event.context["decision_status"]).to eq("applied")
        expect(event.inputs).to include("reason" => "Draft review limit reached")
      end

      it "skips a stale operational-failure escalation after the reset marker clears the live breaker" do
        issue.update!(pr_review_phase: "ready", operational_failure_reset_at: Time.current)
        create_operational_failures!(issue)

        reason = "No meaningful progress for 3 hours after 3 consecutive provider/infrastructure failures"

        result = activity.execute(issue_id: issue.id, reason: reason)

        expect(result).to eq(updated: false)
        expect(issue.reload.pr_review_phase).to eq("ready")
        expect(github_client).not_to have_received(:add_labels_to_issue)
        expect(github_client).not_to have_received(:add_comment)

        decision = OrchestrationDecision.last
        expect(decision.decision_type).to eq("escalate")
        expect(decision.context["decision_status"]).to eq("noop")
        expect(decision.inputs).to include("reason" => reason)
      end

      # @spec PR-ESCALATION-034
      context "when a token-limit escalation decision is delayed" do
        let(:issue) do
          create(:issue, :pull_request,
            pr_review_phase: "escalated",
            pr_escalation_reason: Issue::PR_ESCALATION_REASON_PR_AUTO_CONTINUE_TOKEN_LIMIT)
        end

        let(:stale_reason) { "PR auto-continue token limit reached (137040806/100000000 recorded tokens)" }

        before do
          issue.project.update!(max_pr_auto_continue_tokens: 100_000_000)
        end

        it "does not restore the escalation after an owner unblock granted a bounded allowance", :aggregate_failures do
          create_automatic_token_usage!(137_040_806, issue:)
          expect(PullRequests::Unblock.call(pull_request: issue)).to be_success

          result = activity.execute(
            issue_id: issue.id,
            reason_key: Issue::PR_ESCALATION_REASON_PR_AUTO_CONTINUE_TOKEN_LIMIT,
            reason: stale_reason
          )

          expect(result).to eq(updated: false)
          expect(issue.reload.pr_review_phase).to eq("restarted")
          expect(issue.pr_escalation_reason).to be_nil
          expect(issue.pr_auto_continue_token_limit_override_usage).to eq(137_040_806)
          expect(issue.pr_auto_continue_token_limit_override_allowance).to eq(100_000_000)
          expect(AgentRun.pr_auto_continue_tokens_used(project: issue.project,
            issue: issue, pr_number: issue.github_number)).to eq(137_040_806)
          expect(github_client).not_to have_received(:add_labels_to_issue)
          expect(github_client).not_to have_received(:add_comment)

          decision = OrchestrationDecision.where(actor: "mark_escalated").last
          expect(decision.decision_type).to eq("escalate")
          expect(decision.context["decision_status"]).to eq("noop")
        end

        it "escalates again when new usage exhausts the owner-granted allowance" do
          create_automatic_token_usage!(137_040_806, issue:)
          expect(PullRequests::Unblock.call(pull_request: issue)).to be_success
          create_automatic_token_usage!(100_000_000, issue:)

          result = activity.execute(
            issue_id: issue.id,
            reason_key: Issue::PR_ESCALATION_REASON_PR_AUTO_CONTINUE_TOKEN_LIMIT,
            reason: stale_reason
          )

          expect(result).to eq(updated: true)
          expect(issue.reload.pr_review_phase).to eq("escalated")
          expect(issue.pr_escalation_reason).to eq("pr_auto_continue_token_limit")
          expect(github_client).to have_received(:add_labels_to_issue)
            .with(issue.project.full_name, issue.github_number, [ described_class::PAID_ESCALATED_LABEL ])
          expect(github_client).to have_received(:add_comment)
            .with(anything, anything, a_string_including("237040806/237040806"))
        end

        it "does not apply the escalation when the recorded usage no longer reaches the limit" do
          create_automatic_token_usage!(50_000_000, issue:)
          issue.update!(pr_review_phase: "ready", pr_escalation_reason: nil)

          result = activity.execute(
            issue_id: issue.id,
            reason_key: Issue::PR_ESCALATION_REASON_PR_AUTO_CONTINUE_TOKEN_LIMIT,
            reason: stale_reason
          )

          expect(result).to eq(updated: false)
          expect(issue.reload.pr_review_phase).to eq("ready")
          expect(github_client).not_to have_received(:add_labels_to_issue)
          expect(github_client).not_to have_received(:add_comment)
        end

        it "does not restore the hold when the pull request changed after the decision was made" do
          create_automatic_token_usage!(137_040_806, issue:)
          allow(Projects::EnsureStandardLabels).to receive(:call) do
            issue.update!(pr_review_phase: "ready", pr_escalation_reason: nil)
            ensure_labels_result
          end

          result = activity.execute(
            issue_id: issue.id,
            reason_key: Issue::PR_ESCALATION_REASON_PR_AUTO_CONTINUE_TOKEN_LIMIT,
            reason: stale_reason
          )

          expect(result).to eq(updated: false)
          expect(issue.reload.pr_review_phase).to eq("ready")
          expect(github_client).not_to have_received(:add_labels_to_issue)
          expect(github_client).not_to have_received(:add_comment)
        end
      end
    end

    context "when label addition fails" do
      let(:issue) do
        create(:issue, :pull_request,
          pr_review_phase: "draft")
      end

      before do
        allow(github_client).to receive(:add_labels_to_issue)
          .and_raise(GithubClient::Error, "Not found")
      end

      # Unlike a failed label-catalog sync (which bails out above), a failed
      # label write after a successful sync still escalates: the hold must
      # reach the owner, and the scan re-applies a missing paid-escalated
      # label so the remote state converges with the local phase.
      # @spec PR-ESCALATION-019 @spec PR-ESCALATION-021
      it "still updates the phase" do
        activity.execute(issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("escalated")
      end

      it "still keeps the local label aligned with the escalated phase" do
        activity.execute(issue_id: issue.id)

        expect(issue.reload.labels).to include(described_class::PAID_ESCALATED_LABEL)
      end

      it "still returns updated: true" do
        result = activity.execute(issue_id: issue.id)

        expect(result[:updated]).to be true
      end
    end

    context "when ensuring standard labels reports errors" do
      let(:issue) do
        create(:issue, :pull_request,
          pr_review_phase: "draft")
      end
      let(:ensure_labels_result) do
        instance_double(
          Projects::EnsureStandardLabels::Result,
          any_errors?: true,
          errors: [ { name: described_class::PAID_ESCALATED_LABEL, error: "sync failed" } ]
        )
      end

      before do
        allow(github_client).to receive(:add_labels_to_issue)
      end

      # @spec GH-LABELS-005
      it "bails out before escalating locally or remotely" do
        result = activity.execute(issue_id: issue.id)

        expect(result).to eq(updated: false)
        expect(issue.reload.pr_review_phase).to eq("draft")
        expect(issue.reload.labels).not_to include(described_class::PAID_ESCALATED_LABEL)
        expect(github_client).not_to have_received(:add_labels_to_issue)
        expect(github_client).not_to have_received(:add_comment)
      end

      it "does not remove paid-ready before the label catalog is synced" do
        issue.update!(pr_review_phase: "ready", labels: [ "paid-ready" ])

        activity.execute(issue_id: issue.id)

        expect(github_client).not_to have_received(:remove_label_from_issue)
      end
    end

    context "when ensuring standard labels reports errors unrelated to escalation" do
      let(:issue) do
        create(:issue, :pull_request,
          pr_review_phase: "draft")
      end
      let(:ensure_labels_result) do
        instance_double(
          Projects::EnsureStandardLabels::Result,
          any_errors?: true,
          errors: [ { name: "P2", error: "Multiple Paid-owned categories claim the label 'P2'" } ]
        )
      end

      before do
        allow(github_client).to receive(:add_labels_to_issue)
      end

      # @spec GH-LABELS-005
      it "still escalates, since paid-escalated and paid-ready are unaffected" do
        result = activity.execute(issue_id: issue.id)

        expect(result).to eq(updated: true)
        expect(issue.reload.pr_review_phase).to eq("escalated")
      end
    end

    context "when ensuring standard labels reports a paid-ready sync failure on an issue without paid-ready" do
      let(:issue) do
        create(:issue, :pull_request,
          pr_review_phase: "draft",
          labels: [ "paid-automation" ])
      end
      let(:ensure_labels_result) do
        instance_double(
          Projects::EnsureStandardLabels::Result,
          any_errors?: true,
          errors: [ { name: "paid-ready", error: "Unable to reconcile color/description drift" } ]
        )
      end

      before do
        allow(github_client).to receive(:add_labels_to_issue)
      end

      # @spec GH-LABELS-005
      # The activity only needs to remove paid-ready when it is present on
      # the issue, so a paid-ready sync failure must not block escalation
      # for a draft PR that does not carry the label.
      it "still escalates, since the issue has no paid-ready label to remove" do
        result = activity.execute(issue_id: issue.id)

        expect(result).to eq(updated: true)
        expect(issue.reload.pr_review_phase).to eq("escalated")
        expect(github_client).to have_received(:add_labels_to_issue)
          .with(issue.project.full_name, issue.github_number, [ described_class::PAID_ESCALATED_LABEL ])
      end

      it "does not attempt to remove paid-ready when it is not on the issue" do
        activity.execute(issue_id: issue.id)

        expect(github_client).not_to have_received(:remove_label_from_issue)
      end
    end

    context "when ensuring standard labels reports a paid-ready sync failure on an issue with paid-ready" do
      # paid-ready becomes a blocking dependency only when the issue currently
      # has that label — otherwise the activity has nothing to remove and a
      # catalog drift on the unrelated label must not stop the escalation.
      let(:issue) do
        create(:issue, :pull_request,
          pr_review_phase: "ready",
          labels: [ "paid-generated", "paid-automation", "paid-ready" ])
      end
      let(:ensure_labels_result) do
        instance_double(
          Projects::EnsureStandardLabels::Result,
          any_errors?: true,
          errors: [ { name: "paid-ready", error: "Unable to reconcile color/description drift" } ]
        )
      end

      before do
        allow(github_client).to receive(:add_labels_to_issue)
      end

      # @spec GH-LABELS-005
      it "bails out so the PR never loses paid-ready locally without a synced catalog entry" do
        result = activity.execute(issue_id: issue.id)

        expect(result).to eq(updated: false)
        expect(issue.reload.pr_review_phase).to eq("ready")
        expect(github_client).not_to have_received(:add_labels_to_issue)
      end

      it "does not remove paid-ready before the label catalog is synced" do
        activity.execute(issue_id: issue.id)

        expect(github_client).not_to have_received(:remove_label_from_issue)
      end
    end

    context "when comment posting fails" do
      let(:issue) do
        create(:issue, :pull_request,
          pr_review_phase: "draft")
      end

      before do
        allow(github_client).to receive(:add_labels_to_issue)
        allow(github_client).to receive(:add_comment)
          .and_raise(GithubClient::Error, "API error")
      end

      it "still updates the phase" do
        activity.execute(issue_id: issue.id)

        expect(issue.reload.pr_review_phase).to eq("escalated")
      end

      it "still adds the label" do
        activity.execute(issue_id: issue.id)

        expect(github_client).to have_received(:add_labels_to_issue)
          .with(issue.project.full_name, issue.github_number, [ described_class::PAID_ESCALATED_LABEL ])
      end

      it "still returns updated: true" do
        result = activity.execute(issue_id: issue.id)

        expect(result[:updated]).to be true
      end
    end

    context "when issue carries the paid-ready label" do
      let(:issue) do
        create(:issue, :pull_request,
          pr_review_phase: "ready",
          labels: [ "paid-generated", "paid-automation", "paid-ready" ])
      end

      before do
        allow(github_client).to receive(:add_labels_to_issue)
      end

      it "removes the paid-ready label so the label reflects the escalated state" do
        activity.execute(issue_id: issue.id)

        expect(github_client).to have_received(:remove_label_from_issue)
          .with(issue.project.full_name, issue.github_number, "paid-ready")
      end

      it "removes the paid-ready label locally when escalating" do
        activity.execute(issue_id: issue.id)

        expect(issue.reload.labels).to include(described_class::PAID_ESCALATED_LABEL)
        expect(issue.reload.labels).not_to include("paid-ready")
      end

      it "still adds paid-escalated even if removing paid-ready fails" do
        allow(github_client).to receive(:remove_label_from_issue)
          .and_raise(GithubClient::Error, "transient")

        activity.execute(issue_id: issue.id)

        expect(github_client).to have_received(:add_labels_to_issue)
          .with(issue.project.full_name, issue.github_number, [ described_class::PAID_ESCALATED_LABEL ])
      end
    end

    context "when issue does not carry the paid-ready label" do
      let(:issue) do
        create(:issue, :pull_request, pr_review_phase: "draft", labels: [ "paid-automation" ])
      end

      before do
        allow(github_client).to receive(:add_labels_to_issue)
      end

      it "does not call remove_label_from_issue for paid-ready" do
        activity.execute(issue_id: issue.id)

        expect(github_client).not_to have_received(:remove_label_from_issue)
          .with(anything, anything, "paid-ready")
      end
    end

    context "when issue is missing" do
      it "returns updated: false" do
        result = activity.execute(issue_id: -1)

        expect(result[:updated]).to be false
      end
    end
  end
end
