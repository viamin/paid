# frozen_string_literal: true

require "rails_helper"

# @spec OPERATOR-INBOX-010
RSpec.describe Inbox::Count do
  around do |example|
    original_store = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rails.cache = original_store
  end

  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:project) do
    create(
      :project,
      account: account,
      created_by: user,
      auto_pick_enabled: true,
      active: true,
      auto_merge_mode: "all",
      owner_reviewer_login: "viamin",
      owner: "acme",
      repo: "alpha"
    )
  end

  describe ".call" do
    # @spec OPERATOR-INBOX-010 AUTO-PICK-QUEUE-015
    it "invalidates a warm count when a cycle appears, stops blocking or is repaired" do
      first = create(:issue, project:)
      second = create(:issue, project:)
      create(:issue_dependency, issue: first, depends_on_issue: second)
      expect(described_class.call(user:)).to eq(0)

      edge = create_legacy_issue_dependency(issue: second, depends_on_issue: first)
      expect(described_class.call(user:)).to eq(1)
      second.update!(paid_state: "completed")
      expect(described_class.call(user:)).to eq(0)
      second.update!(paid_state: "new")
      expect(described_class.call(user:)).to eq(1)
      first.update!(github_state: "closed")
      expect(described_class.call(user:)).to eq(0)
      first.update!(github_state: "open")
      expect(described_class.call(user:)).to eq(1)
      edge.destroy!
      expect(described_class.call(user:)).to eq(0)
    end

    # @spec OPERATOR-INBOX-010 INBOX-FOUNDATION-010
    it "excludes questionless rows and refreshes when questions change without a state transition" do
      issue = create(:issue, :needs_input, project:, needs_input_questions: [])
      expect(described_class.call(user:)).to eq(0)

      issue.update!(needs_input_questions: [ "Which option?" ])
      expect(described_class.call(user:)).to eq(1)

      issue.update!(needs_input_questions: [])
      expect(described_class.call(user:)).to eq(0)
    end

    # @spec INBOX-PHASE-RELEVANCE-009
    it "excludes personally removed requests while the phase rollout is off" do
      allow(GithubClient).to receive(:new).and_return(instance_double(GithubClient, issue_comments: []))
      create(:issue, :needs_input, project:, github_state: "open",
        needs_input_questions: [ "Which behavior?" ])
      entry = Inbox::Queue.call(user:).first

      Inbox::Removals::Remove.call(entry:, user:)

      expect(described_class.call(user:)).to eq(0)
      expect(Inbox::Queue.call(user:)).to be_empty
    end

    # @spec INBOX-PHASE-RELEVANCE-009
    it "reads only affected entry lanes for personal removals when the phase rollout is off" do
      allow(GithubClient).to receive(:new).and_return(instance_double(GithubClient, issue_comments: []))
      removed = create(:issue, :needs_input, project:, github_state: "open",
        needs_input_questions: [ "Which behavior?" ])
      create(:issue, :needs_input, project:, github_state: "open",
        needs_input_questions: [ "Still visible?" ])
      Inbox::Removals::Remove.call(entry: Inbox::Queue.find_entry(
        user:, entry_id: "#{Inbox::Queue::CLARIFYING_QUESTIONS_KIND}:#{removed.id}"
      ), user:)

      allow(Inbox::Queue).to receive(:call).and_call_original
      expect(described_class.call(user:)).to eq(1)
      expect(Inbox::Queue).not_to have_received(:call).with(user:, scope: Inbox::Queue::ACTIONABLE_SCOPE)
    end

    # @spec INBOX-PHASE-RELEVANCE-009 @spec FEATURE-APPROVAL-013
    # The feature-decision lane is counted through Inbox::Queue.call, which
    # already drops suppressed entries, so its removals must not be subtracted
    # a second time. The badge must stay equal to the rendered list.
    it "does not double-subtract a removed feature decision while the phase rollout is off" do
      allow(GithubClient).to receive(:new).and_return(instance_double(GithubClient, issue_comments: []))
      create(:issue, :needs_input, project:, github_state: "open",
        needs_input_questions: [ "Still visible?" ])
      feature_intent = create(:feature_intent, :ready_for_approval, project:)
      Inbox::Removals::Remove.call(entry: Inbox::Queue.find_entry(
        user:, entry_id: "#{Inbox::Queue::FEATURE_DECISION_KIND}:#{feature_intent.id}"
      ), user:)

      expect(described_class.call(user:)).to eq(Inbox::Queue.call(user:).size)
      expect(described_class.call(user:)).to eq(1)
    end

    # @spec DESIGN-RECONCILIATION-001
    it "counts open traceability gaps and invalidates after resolution" do
      finding = create(:design_artifact_finding, project: project, account: account)

      expect(described_class.call(user: user)).to eq(1)

      finding.resolve!

      expect(described_class.call(user: user)).to eq(0)
    end

    # @spec OPERATOR-INBOX-020 DESIGN-RECONCILIATION-001
    it "does not count informational deferred-state findings, keeping badge and list parity" do
      create(:design_artifact_finding, project: project, account: account, state: "deferred", status: "open")

      expect(described_class.call(user: user)).to eq(0)
      expect(Inbox::Queue.call(user: user, kind: Inbox::Queue::TRACEABILITY_GAP_KIND)).to be_empty
    end

    # @spec OPERATOR-INBOX-020
    it "counts unverifiable coverage failures so an access problem stays visible" do
      create(:design_artifact_finding, project: project, account: account, state: "unverifiable")

      expect(described_class.call(user: user)).to eq(1)
      expect(Inbox::Queue.call(user: user, kind: Inbox::Queue::TRACEABILITY_GAP_KIND)).to be_present
    end

    it "counts needs_input candidates, merge approvals, and open plan reviews" do
      create(:issue, :needs_input, project: project, needs_input_questions: [ "Which option?" ])
      create(:issue, :needs_input, project: project, needs_input_questions: [ "Which option?" ])
      create_merge_approval_pr
      create(:decomposition_decision, project: project, workflow_id: "wf-1", decision_key: "wf-1:pending", decision_type: "planning_outcome", outcome: "plan_pending_review")
      create(:notification, :error, account: account, subject: project, blocking: true)

      expect(described_class.call(user: user)).to eq(5)
    end

    it "counts a stalled draft once through source recovery, not merge approval" do # @spec OPERATOR-INBOX-002M
      source_issue = create(:issue, project:, paid_state: "manual_review",
        manual_review_reason: "Draft PR #72 stopped before review readiness: Container stopped")
      pull_request = create(:issue, :pull_request, project:, parent_issue: source_issue,
        github_number: 72, pr_review_phase: "draft")
      create(:agent_run, :timeout, project:, issue: source_issue,
        pull_request_number: pull_request.github_number, goal: "create_pr")

      expect(described_class.call(user:)).to eq(1)
      expect(Inbox::Queue.call(user:, kind: Inbox::Queue::MERGE_APPROVAL_KIND)).to be_empty
    end

    it "removes source recovery from the count when its draft closes" do # @spec OPERATOR-INBOX-002M
      source_issue = create(:issue, project:, paid_state: "manual_review",
        manual_review_reason: "Draft PR #73 stopped before review readiness: Container stopped")
      pull_request = create(:issue, :pull_request, project:, parent_issue: source_issue,
        github_number: 73, pr_review_phase: "draft")
      create(:agent_run, :timeout, project:, issue: source_issue,
        pull_request_number: pull_request.github_number, goal: "create_pr", error_message: "Container stopped")

      expect { pull_request.update!(github_state: "closed") }
        .to change { described_class.call(user:) }.from(1).to(0)
      expect(source_issue.reload).to have_attributes(paid_state: "completed", manual_review_reason: nil)
    end

    it "preserves an independent source hold when its draft closes" do # @spec OPERATOR-INBOX-002M
      source_issue = create(:issue, project:, paid_state: "manual_review", manual_review_reason: "operator note")
      pull_request = create(:issue, :pull_request, project:, parent_issue: source_issue,
        github_number: 75, pr_review_phase: "draft")
      create(:agent_run, :timeout, project:, issue: source_issue,
        pull_request_number: pull_request.github_number, goal: "create_pr")

      expect { pull_request.update!(github_state: "closed") }
        .not_to change { described_class.call(user:) }.from(1)
      expect(source_issue.reload).to have_attributes(paid_state: "manual_review", manual_review_reason: "operator note")
    end

    # @spec OPERATOR-INBOX-002D
    it "counts open manual_review issues" do
      create(:issue, project: project, paid_state: "manual_review", manual_review_reason: "Round limit reached.")
      create(:issue, :closed, project: project, paid_state: "manual_review", manual_review_reason: "Round limit reached.")

      expect(described_class.call(user: user)).to eq(1)
    end

    # @spec INTENT-CONFORMANCE-006
    it "counts open PRs blocked by intent_conformance_ok" do
      create_intent_conformance_pr
      create(:issue, :closed, :pull_request, project: project, pr_review_phase: "ready",
        auto_merge_evaluated_at: Time.current, auto_merge_blockers: intent_conformance_snapshot)

      expect(described_class.call(user: user)).to eq(1)
    end

    # @spec OPERATOR-INBOX-002E
    it "counts open retry-limited issues and PRs, including push-permission abandonments" do
      create(:issue, project: project, runner_retry_abandoned_at: 1.hour.ago, runner_retry_abandon_reason: "All available runners reached the per-issue retry cap (3).")
      create(
        :issue, :pull_request, project: project, github_number: 91,
        runner_retry_abandoned_at: 1.hour.ago,
        runner_retry_abandon_reason: "#{Issue::PUSH_PERMISSION_ABANDON_PREFIX} missing workflows permission"
      )
      create(:issue, :closed, project: project, runner_retry_abandoned_at: 1.hour.ago, runner_retry_abandon_reason: "stale")

      expect(described_class.call(user: user)).to eq(2)
    end

    # @spec OPERATOR-INBOX-002J
    it "counts draft and restarted TDD test-review PRs but not ready, merged, closed, or unlabeled ones" do
      create_tdd_test_review_pr(github_number: 92)
      create_tdd_test_review_pr(github_number: 93, pr_review_phase: "restarted")
      create_tdd_test_review_pr(github_number: 94, pr_review_phase: "ready")
      create_tdd_test_review_pr(github_number: 95, pr_review_phase: "merged")
      create_tdd_test_review_pr(github_number: 96, github_state: "closed")
      create(:issue, :pull_request, project: project, github_number: 97, pr_review_phase: "draft")

      expect(described_class.call(user: user)).to eq(2)
    end

    # @spec OPERATOR-INBOX-002J @spec INBOX-FOUNDATION-006
    it "counts TDD test-review PRs even when the project's auto-pick is off" do
      auto_pick_off_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true, owner: "acme", repo: "zeta")
      create_tdd_test_review_pr(github_number: 98, project: auto_pick_off_project)

      expect(described_class.call(user: user)).to eq(1)
    end

    # @spec OPERATOR-INBOX-002J
    it "excludes TDD test-review PRs on projects from other accounts" do
      other_user = create(:user, account: create(:account))
      other_account_project = create(:project, account: other_user.account, created_by: other_user, active: true, owner: "acme", repo: "zeta")
      create_tdd_test_review_pr(github_number: 98, project: other_account_project)

      expect(described_class.call(user: user)).to eq(0)
    end

    # @spec OPERATOR-INBOX-002J
    it "bumps the cache automatically when the test-review label is applied or replaced by a verdict" do
      pr = create(:issue, :pull_request, project: project, github_number: 99, pr_review_phase: "draft", labels: [ "paid-generated" ])
      first = described_class.call(user: user)

      pr.update!(labels: [ "paid-generated", Inbox::Queue::TDD_TESTS_READY_FOR_REVIEW_LABEL ])
      after_label = described_class.call(user: user)

      pr.update!(labels: [ "paid-generated", "paid-tests-approved" ])
      after_verdict = described_class.call(user: user)

      expect(first).to eq(0)
      expect(after_label).to eq(1)
      expect(after_verdict).to eq(0)
    end

    # @spec PARTIAL-CLOSEOUT-002 @spec PARTIAL-CLOSEOUT-009 @spec PARTIAL-CLOSEOUT-037
    it "counts accepted open partial-closeout issues until GitHub closure is observed" do
      create_partial_closeout_issue(github_number: 300)
      create_partial_closeout_issue(github_number: 301) do |issue|
        issue.update_columns(paused: true)
      end
      accepted = create_partial_closeout_issue(github_number: 302)
      accept_closeout(accepted)

      expect(described_class.call(user: user)).to eq(2)

      accepted.update!(github_state: "closed", closed_at: Time.current)

      expect(described_class.call(user: user)).to eq(1)
    end

    # @spec PARTIAL-CLOSEOUT-009 — the badge follows lane membership transitions
    it "bumps the cache automatically when a continuation request opens" do
      issue = create_partial_closeout_issue(github_number: 303)
      first = described_class.call(user: user)

      create(:issue_continuation_request, issue: issue, project: project, requested_by: user)
      after_request = described_class.call(user: user)

      expect(first).to eq(1)
      expect(after_request).to eq(0)
    end

    # @spec OPERATOR-INBOX-002E @spec INBOX-FOUNDATION-006
    it "counts retry-limited issues even when the project's auto-pick is off" do
      auto_pick_off_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true, owner: "acme", repo: "zeta")
      create(:issue, project: auto_pick_off_project, runner_retry_abandoned_at: 1.hour.ago, runner_retry_abandon_reason: "capped")

      expect(described_class.call(user: user)).to eq(1)
    end

    # @spec OPERATOR-INBOX-002E
    it "excludes retry-limited issues on projects from other accounts" do
      other_user = create(:user, account: create(:account))
      other_account_project = create(:project, account: other_user.account, created_by: other_user, active: true, owner: "acme", repo: "zeta")
      create(:issue, project: other_account_project, runner_retry_abandoned_at: 1.hour.ago, runner_retry_abandon_reason: "capped")

      expect(described_class.call(user: user)).to eq(0)
    end

    # @spec OPERATOR-INBOX-002E
    it "bumps the cache automatically when an issue is abandoned or cleared via runner_retry_abandoned_at" do
      issue = create(:issue, project: project)
      first = described_class.call(user: user)

      issue.update!(runner_retry_abandoned_at: 1.hour.ago, runner_retry_abandon_reason: "All available runners reached the per-issue retry cap (3).")
      after_abandon = described_class.call(user: user)

      issue.clear_runner_retry_abandonment!
      after_clear = described_class.call(user: user)

      expect(first).to eq(0)
      expect(after_abandon).to eq(1)
      expect(after_clear).to eq(0)
    end

    # @spec OPERATOR-INBOX-002E
    it "bumps the cache automatically when a retry-limited issue closes on GitHub" do
      issue = create(:issue, project: project, runner_retry_abandoned_at: 1.hour.ago, runner_retry_abandon_reason: "All available runners reached the per-issue retry cap (3).")
      first = described_class.call(user: user)

      issue.update!(github_state: "closed")
      after_close = described_class.call(user: user)

      issue.update!(github_state: "open")
      after_reopen = described_class.call(user: user)

      expect(first).to eq(1)
      expect(after_close).to eq(0)
      expect(after_reopen).to eq(1)
    end

    # @spec FEATURE-APPROVAL-013
    it "counts open feature intents, including on projects with auto-pick off" do
      create(:feature_intent, :ready_for_approval, project: project)
      planning_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true, owner: "acme", repo: "planning")
      create(:feature_intent, :ready_for_approval, project: planning_project)
      create(:feature_intent, project: project, status: "released")

      expect(described_class.call(user: user)).to eq(2)
    end

    # @spec CHANGE-INTENT-INBOX-001
    it "counts pending-review Change Intent Records, including on projects with auto-pick off" do
      create(:change_intent, :draft, project: project)
      create(:change_intent, :draft, status: "requested_changes", project: project,
        requested_changes_at: 1.hour.ago, requested_changes_reason: "Reword.")
      create(:change_intent, status: "active", project: project)
      planning_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true, owner: "acme", repo: "planning")
      create(:change_intent, :draft, project: planning_project)

      expect(described_class.call(user: user)).to eq(3)
    end

    # @spec CHANGE-INTENT-INBOX-001
    it "excludes pending-review Change Intent Records from accounts the user cannot see" do
      create(:change_intent, :draft, project: project)
      other_user = create(:user, account: create(:account))
      hidden_project = create(
        :project,
        account: other_user.account,
        created_by: other_user,
        auto_pick_enabled: false,
        active: true,
        owner: "acme",
        repo: "private"
      )
      create(:change_intent, :draft, project: hidden_project)

      expect(described_class.call(user: user)).to eq(1)
    end

    # @spec CHANGE-INTENT-INBOX-001
    it "bumps the cache automatically when a draft is created and when it transitions into requested_changes or active" do
      first = described_class.call(user: user)

      create(:change_intent, :draft, project: project)
      after_create = described_class.call(user: user)

      draft = create(:change_intent, :draft, project: project)
      draft.update!(status: "requested_changes", requested_changes_at: Time.current, requested_changes_reason: "Reword.")
      after_request = described_class.call(user: user)

      draft.activate!
      after_activate = described_class.call(user: user)

      expect(first).to eq(0)
      expect(after_create).to eq(1)
      expect(after_request).to eq(2)
      expect(after_activate).to eq(1)
    end

    # @spec CHANGE-INTENT-INBOX-001
    it "refreshes the cached count when a pending-review Change Intent Record is discarded" do
      draft = create(:change_intent, :draft, project: project)
      first = described_class.call(user: user)

      ChangeIntents::DiscardDraft.call(change_intent: draft)

      expect(first).to eq(1)
      expect(described_class.call(user: user)).to eq(0)
    end

    it "excludes closed needs_input issues" do
      create(:issue, :needs_input, project: project, needs_input_questions: [ "Which option?" ])
      create(:issue, :closed, :needs_input, project: project, needs_input_questions: [ "Which option?" ])

      expect(described_class.call(user: user)).to eq(1)
    end

    # @spec INBOX-FOUNDATION-006
    it "counts needs_input issues even when the project's auto-pick is off, excluding other accounts' projects" do
      auto_pick_off_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true, owner: "acme", repo: "beta")
      other_user = create(:user, account: create(:account))
      other_account_project = create(:project, account: other_user.account, created_by: other_user, active: true, owner: "acme", repo: "gamma")
      create(:issue, :needs_input, project: project, needs_input_questions: [ "Which option?" ])
      create(:issue, :needs_input, project: auto_pick_off_project, needs_input_questions: [ "Which option?" ])
      create(:issue, :needs_input, project: other_account_project, needs_input_questions: [ "Which option?" ])

      expect(described_class.call(user: user)).to eq(2)
    end

    it "returns zero when nothing is waiting" do
      expect(described_class.call(user: user)).to eq(0)
    end

    it "refreshes the cached count after the inbox cache version bumps" do
      # Created directly through the factory (bypassing
      # Orchestration::DecompositionDecisions::Log) so this mutation does not
      # itself trigger the auto-invalidation covered by the tests below —
      # isolating what's under test here to the TTL cache behavior.
      create(:decomposition_decision, project: project, workflow_id: "wf-1", decision_key: "wf-1:pending", decision_type: "planning_outcome", outcome: "plan_pending_review")
      first = described_class.call(user: user)

      create(:decomposition_decision, project: project, workflow_id: "wf-2", decision_key: "wf-2:pending", decision_type: "planning_outcome", outcome: "plan_pending_review")
      cached = described_class.call(user: user)
      Dashboard::CacheVersion.bump(account, scope: Dashboard::CacheVersion::INBOX_SCOPE)
      refreshed = described_class.call(user: user)

      expect(first).to eq(1)
      expect(cached).to eq(1)
      expect(refreshed).to eq(2)
    end

    it "bumps the cache automatically when an issue transitions into needs_input" do
      issue = create(:issue, project: project)
      first = described_class.call(user: user)

      issue.update!(paid_state: "needs_input", needs_input_questions: [ "Which option?" ])
      refreshed = described_class.call(user: user)

      expect(first).to eq(0)
      expect(refreshed).to eq(1)
    end

    # @spec OPERATOR-INBOX-002D @spec ISSUE-ENHANCEMENT-012
    it "bumps the cache automatically when an issue transitions into and out of manual_review" do
      issue = create(:issue, project: project)
      first = described_class.call(user: user)

      issue.update!(paid_state: "manual_review", manual_review_reason: "Round limit reached.")
      after_park = described_class.call(user: user)

      issue.update!(paid_state: "completed")
      after_clear = described_class.call(user: user)

      expect(first).to eq(0)
      expect(after_park).to eq(1)
      expect(after_clear).to eq(0)
    end

    it "refreshes the cached count when a needs_input issue closes and reopens on GitHub" do
      issue = create(:issue, :needs_input, project: project, needs_input_questions: [ "Which option?" ])
      first = described_class.call(user: user)

      issue.update!(github_state: "closed")
      after_close = described_class.call(user: user)

      issue.update!(github_state: "open")
      after_reopen = described_class.call(user: user)

      expect(first).to eq(1)
      expect(after_close).to eq(0)
      expect(after_reopen).to eq(1)
    end

    it "bumps the cache automatically when a plan review decision is logged" do
      Strategies::SeedBaselineOrchestration.call
      first = described_class.call(user: user)

      Orchestration::DecompositionDecisions::Log.call(
        project_id: project.id,
        issue_id: create(:issue, project: project).id,
        decision_key: "wf-2:pending",
        workflow_name: "Workflows::PlanningWorkflow",
        workflow_id: "wf-2",
        decision_type: "planning_outcome",
        outcome: "plan_pending_review"
      )
      refreshed = described_class.call(user: user)

      expect(first).to eq(0)
      expect(refreshed).to eq(1)
    end

    # @spec OPERATOR-INBOX-002B @spec NOTIFICATION-SEVERITY-008
    it "bumps the cache automatically when a blocking notification enters or leaves the inbox" do
      first = described_class.call(user: user)

      notification = create(:notification, :error, account: account, subject: project, blocking: true)
      after_create = described_class.call(user: user)

      notification.update!(resolved_at: Time.current)
      after_resolve = described_class.call(user: user)

      expect(first).to eq(0)
      expect(after_create).to eq(1)
      expect(after_resolve).to eq(0)
    end

    # @spec OPERATOR-INBOX-002B
    it "excludes blocking notifications whose subject does not resolve to a project" do
      create(:notification, :error, account: account, subject: account, blocking: true)

      expect(described_class.call(user: user)).to eq(0)
    end

    # @spec NOTIFICATION-SEVERITY-011
    it "counts runner-scoped blocking notifications when the owner has a visible project" do
      project
      runner = create(:runner, user: user, runner_key: "claude")
      create(:notification, :error, account: account, subject: runner, blocking: true)

      expect(described_class.call(user: user)).to eq(1)
    end

    it "does not count passive code-scanning verification waits" do # @spec EAGER-QUEUE-016 OPERATOR-INBOX-002B
      issue = create(:issue, project: project, source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE)
      attempt = create(:code_scanning_remediation_attempt, issue: issue, status: "verification_blocked")
      create(:notification, :info, account: account, subject: attempt,
        source: "code_scanning_verification_blocked", blocking: false)

      expect(described_class.call(user: user)).to eq(0)
    end

    it "counts actionable code-scanning permission errors" do # @spec EAGER-QUEUE-016 OPERATOR-INBOX-002B
      create(:notification, :error, account: account, subject: project,
        source: "code_scanning_permissions_error", blocking: true)

      expect(described_class.call(user: user)).to eq(1)
    end

    # @spec OPERATOR-INBOX-002B
    it "batch-preloads subject projects for action_required instead of querying per row" do
      described_class.call(user: user)
      create_agent_run_blocking_notification(github_number: 100)
      single_row_queries = count_queries { described_class.call(user: user) }

      create_agent_run_blocking_notification(github_number: 200)
      create_agent_run_blocking_notification(github_number: 300)
      multi_row_queries = count_queries { described_class.call(user: user) }

      expect(multi_row_queries).to eq(single_row_queries)
    end

    it "excludes ready PRs that have not yet been evaluated for auto-merge" do
      create(:issue, :pull_request, project: project)

      expect(described_class.call(user: user)).to eq(0)
    end

    # @spec AUTO-MERGE-009 INBOX-FOUNDATION-008
    it "counts a review-held PR before its auto-merge blocker snapshot exists" do
      project.update!(owner_reviewer_login: nil)
      create(
        :issue,
        :pull_request,
        project: project,
        labels: [ Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL ],
        auto_merge_evaluated_at: nil,
        auto_merge_blockers: nil
      )

      expect(described_class.call(user: user)).to eq(1)
    end

    # @spec INBOX-FOUNDATION-011 OPERATOR-INBOX-002K
    it "counts a clear ready PR awaiting a manual merge decision when auto-merge is disabled" do
      disabled_project = create(
        :project,
        account: account,
        created_by: user,
        auto_pick_enabled: false,
        active: true,
        auto_merge_mode: "off",
        owner_reviewer_login: "viamin",
        owner: "acme",
        repo: "gamma"
      )
      create(
        :issue,
        :pull_request,
        project: disabled_project,
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: { "failed" => [], "not_evaluated" => [] }
      )

      expect(described_class.call(user: user)).to eq(1)
    end

    # @spec INBOX-FOUNDATION-011 OPERATOR-INBOX-002K
    it "refreshes the cached count when auto-merge is turned off for a clear PR" do
      create(
        :issue,
        :pull_request,
        project: project,
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: { "failed" => [], "not_evaluated" => [] }
      )
      first = described_class.call(user: user)

      project.update!(auto_merge_mode: "off")

      expect(first).to eq(0)
      expect(described_class.call(user: user)).to eq(1)
    end

    it "bumps the cache automatically when a PR enters or leaves the merge-approval queue" do
      pr = create(
        :issue,
        :pull_request,
        project: project,
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: { "failed" => [], "not_evaluated" => [] }
      )
      first = described_class.call(user: user)

      pr.update!(awaiting_approval_since: 1.hour.ago, auto_merge_blockers: approval_only_snapshot)
      after_enter = described_class.call(user: user)

      pr.update!(auto_merge_blockers: { "failed" => [], "not_evaluated" => [] })
      after_exit = described_class.call(user: user)

      expect(first).to eq(0)
      expect(after_enter).to eq(1)
      expect(after_exit).to eq(0)
    end

    # @spec OPERATOR-INBOX-002C
    it "counts escalated pull requests on gated projects" do
      create_escalated_pr

      expect(described_class.call(user: user)).to eq(1)
    end

    # @spec OPERATOR-INBOX-002C @spec INBOX-FOUNDATION-006
    it "counts escalated pull requests even when the project's auto-pick is off" do
      auto_pick_off_project = create(
        :project,
        account: account,
        created_by: user,
        auto_pick_enabled: false,
        active: true,
        owner: "acme",
        repo: "delta"
      )
      create(
        :issue,
        :pull_request,
        project: auto_pick_off_project,
        pr_review_phase: "escalated",
        pr_escalation_reason: Issue::PR_ESCALATION_REASON_FAILURE_STREAK
      )

      expect(described_class.call(user: user)).to eq(1)
    end

    # @spec OPERATOR-INBOX-002C
    it "excludes escalated pull requests on projects from other accounts" do
      other_user = create(:user, account: create(:account))
      other_account_project = create(
        :project,
        account: other_user.account,
        created_by: other_user,
        active: true,
        owner: "acme",
        repo: "delta"
      )
      create(
        :issue,
        :pull_request,
        project: other_account_project,
        pr_review_phase: "escalated",
        pr_escalation_reason: Issue::PR_ESCALATION_REASON_FAILURE_STREAK
      )

      expect(described_class.call(user: user)).to eq(0)
    end

    # @spec OPERATOR-INBOX-002C
    it "bumps the cache automatically when a PR enters or leaves the escalated queue" do
      pr = create(:issue, :pull_request, project: project, pr_review_phase: "ready")
      first = described_class.call(user: user)

      pr.update!(pr_review_phase: "escalated", pr_escalation_reason: Issue::PR_ESCALATION_REASON_FAILURE_STREAK)
      after_escalate = described_class.call(user: user)

      pr.update!(pr_review_phase: "ready", pr_escalation_reason: nil)
      after_clear = described_class.call(user: user)

      expect(first).to eq(0)
      expect(after_escalate).to eq(1)
      expect(after_clear).to eq(0)
    end
  end

  def create_escalated_pr(github_number: 88, reason: Issue::PR_ESCALATION_REASON_FAILURE_STREAK, **attrs)
    create(
      :issue,
      :pull_request,
      project: project,
      github_number: github_number,
      pr_review_phase: "escalated",
      pr_escalation_reason: reason,
      **attrs
    )
  end

  # A draft PR parked at the TDD red-phase gate (OPERATOR-INBOX-002J).
  def create_tdd_test_review_pr(github_number:, pr_review_phase: "draft", **attrs)
    create(
      :issue,
      :pull_request,
      project: project,
      github_number: github_number,
      pr_review_phase: pr_review_phase,
      labels: [ "paid-generated", "paid-automation", Inbox::Queue::TDD_TESTS_READY_FOR_REVIEW_LABEL ],
      **attrs
    )
  end

  def create_agent_run_blocking_notification(github_number:)
    issue = create(:issue, project: project, github_number: github_number)
    agent_run = create(:agent_run, project: project, issue: issue)
    create(:notification, :error, account: account, subject: agent_run, blocking: true)
  end

  def create_merge_approval_pr
    create(
      :issue,
      :pull_request,
      project: project,
      auto_merge_evaluated_at: Time.current,
      awaiting_approval_since: 2.hours.ago,
      auto_merge_blockers: approval_only_snapshot
    )
  end

  def approval_only_snapshot
    {
      "failed" => [ {
        "signal" => "owner_approved",
        "status" => "failed",
        "reason_code" => "owner_approval_missing",
        "sanitized_message" => "Owner approval is missing.",
        "next_action" => "Ask the owner to approve."
      } ],
      "not_evaluated" => []
    }
  end

  def create_intent_conformance_pr
    create(
      :issue,
      :pull_request,
      project: project,
      auto_merge_evaluated_at: Time.current,
      auto_merge_blockers: intent_conformance_snapshot
    )
  end

  # An open issue with a merged partial PR linked via parent_issue_id — the
  # canonical partial-closeout stall (#4120).
  def create_partial_closeout_issue(github_number:, merged_pr_number: 14, **attrs, &block)
    issue = create(:issue, project: project, github_number: github_number, paid_state: "in_progress", **attrs)
    create(
      :issue,
      :pull_request,
      project: project,
      github_number: merged_pr_number,
      github_state: "closed",
      pr_review_phase: "merged",
      parent_issue_id: issue.id,
      created_at: 2.days.ago
    )
    block&.call(issue)
    issue
  end

  def accept_closeout(issue)
    run = create(:agent_run, :completed, project: issue.project, issue: issue)
    run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(run, {
      "criteria" => [ { "criterion" => "the work", "state" => "satisfied" } ], "gaps" => []
    }) })
  end

  def intent_conformance_snapshot
    {
      "failed" => [ {
        "signal" => "intent_conformance_ok",
        "status" => "failed",
        "reason_code" => "intent_conformance_blocked",
        "sanitized_message" => "This pull request's conformance with the approved design has not been confirmed.",
        "next_action" => "Review the intent-conformance decision in the Inbox."
      } ],
      "not_evaluated" => []
    }
  end
  describe "project setup pending Inbox count" do
    # @spec PROJECT-READINESS-005
    it "counts the same authorized auto-pick-disabled project as the queue" do
      account = create(:account)
      user = create(:user, account: account)
      project = create(:project, account:, created_by: user, auto_pick_enabled: false, tdd_mode: "strict",
        readiness_gaps: [ { "description" => "CI is required." } ])

      expect(described_class.call(user:)).to eq(1)
      expect(Inbox::Queue.call(user:, kind: Inbox::Queue::PROJECT_SETUP_PENDING_KIND).map(&:project)).to eq([ project ])
    end

    # @spec PROJECT-READINESS-005 @spec PROJECT-READINESS-011
    it "counts a verification-only project with persisted setup gaps" do
      account = create(:account)
      user = create(:user, account: account)
      project = create(:project, account:, created_by: user, tdd_mode: "off",
        screenshot_settings: { "verification_enabled" => true },
        readiness_gaps: [ { "description" => "Start the application." } ])

      expect(described_class.call(user:)).to eq(1)
      expect(Inbox::Queue.call(user:, kind: Inbox::Queue::PROJECT_SETUP_PENDING_KIND).map(&:project)).to eq([ project ])
    end

    it "agrees with the list for unavailable repository profile detection" do # @spec PROJECT-READINESS-014
      account = create(:account)
      user = create(:user, account: account)
      project = create(:project, account:, created_by: user, tdd_mode: "strict", readiness_gaps: [ {
        "kind" => "repository_profile_unavailable",
        "description" => "Repository profile detection is unavailable.",
        "evidence" => { "detection" => "unavailable", "action" => "refresh_repository_profile" }
      } ])

      expect(described_class.call(user:)).to eq(1)
      expect(Inbox::Queue.call(user:, kind: Inbox::Queue::PROJECT_SETUP_PENDING_KIND).map(&:project)).to eq([ project ])
    end
  end

  # @spec INBOX-PHASE-RELEVANCE-005 @spec INBOX-PHASE-RELEVANCE-009
  describe "phase relevance and personal removal" do
    let(:issues) do
      Array.new(2) do
        create(:issue, :needs_input, project: project, github_state: "open",
          needs_input_questions: [ "Which behavior?" ])
      end
    end

    before do
      allow(GithubClient).to receive(:new).and_return(instance_double(GithubClient, issue_comments: []))
      FeatureFlags.enable!(:automation_phases, project: project)
      project.update!(
        Automation::PhaseSettings::SETTINGS_KEY => {
          Automation::PhaseSettings::PHASES_KEY => { "issue_preparation" => false },
          Automation::PhaseSettings::RELEASE_KEY => false,
          Automation::PhaseSettings::DEPLOYMENT_KEY => false
        }
      )
      issues
    end

    it "agrees with the list about requests held back by a disabled phase" do
      expect(described_class.call(user: user)).to eq(0)
      expect(Inbox::Queue.call(user: user)).to be_empty
      expect(Inbox::Queue.call(user: user, scope: Inbox::Queue::DISABLED_PHASES_SCOPE).size).to eq(2)
    end

    it "agrees with the list when a continuation grant covers a disabled phase" do
      create(:work_item_continuation_grant, project:, issue: issues.first,
        start_phase: "issue_preparation", endpoint: "coding")

      expect(described_class.call(user: user)).to eq(Inbox::Queue.call(user: user).size).and eq(1)
    end

    it "agrees with the list while an explicitly started manual action is outstanding" do
      create(:agent_run, project:, issue: issues.first, goal: "create_pr", trigger_type: "manual", status: "queued")

      expect(described_class.call(user: user)).to eq(Inbox::Queue.call(user: user).size).and eq(1)
    end

    it "agrees with the list about evidence-derived manual review ownership" do
      create(:issue, project:, paid_state: "manual_review", github_state: "open",
        manual_review_reason: "Enhancement needs clarification.")

      expect(described_class.call(user: user)).to eq(Inbox::Queue.call(user: user).size).and eq(0)
    end

    it "agrees with the list about platform-owned traceability findings" do
      project.update!(
        Automation::PhaseSettings::SETTINGS_KEY => {
          Automation::PhaseSettings::PHASES_KEY => { "issue_preparation" => false, "coding" => false },
          Automation::PhaseSettings::RELEASE_KEY => false,
          Automation::PhaseSettings::DEPLOYMENT_KEY => false
        }
      )
      create(:design_artifact_finding, project:, account:, state: "unverifiable")

      expect(described_class.call(user: user)).to eq(Inbox::Queue.call(user: user).size).and eq(1)
    end

    it "agrees with the list about personally removed requests" do
      configure_issue_preparation
      entry = Inbox::Queue.call(user: user).first
      Inbox::Removals::Remove.call(entry:, user:)

      expect(described_class.call(user: user)).to eq(Inbox::Queue.call(user: user).size)
    end

    def configure_issue_preparation
      project.update!(
        Automation::PhaseSettings::SETTINGS_KEY => {
          Automation::PhaseSettings::PHASES_KEY => { "issue_preparation" => true },
          Automation::PhaseSettings::RELEASE_KEY => false,
          Automation::PhaseSettings::DEPLOYMENT_KEY => false
        }
      )
    end
  end
end
