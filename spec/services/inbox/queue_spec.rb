# frozen_string_literal: true

require "rails_helper"

RSpec.describe Inbox::Queue do
  include_context "with stable inbox project"

  let(:questions_body) do
    <<~BODY
      <!-- paid:enhance-issue -->

      ## Clarifying questions
      1. What is the expected behavior?
    BODY
  end
  # Factory projects come with a `github_token`, so `github_credential_present?`
  # returns true and the new `context_markdown` accessor tries to fetch issue
  # comments from GitHub. Stub the client by default so the queue builds
  # without hitting the network; tests that exercise context loading override
  # this to return real comment fixtures.
  let(:github_client) { instance_double(GithubClient, issue_comments: []) }
  let(:issue_lane_kinds) do
    [
      described_class::CLARIFYING_QUESTIONS_KIND,
      described_class::MANUAL_REVIEW_KIND,
      described_class::RETRY_LIMITED_KIND,
      described_class::TEST_REVIEW_PENDING_KIND,
      described_class::MERGE_APPROVAL_KIND,
      described_class::INTENT_CONFORMANCE_KIND
    ]
  end

  before do
    allow(GithubClient).to receive(:new).and_return(github_client)
  end

  # @spec INBOX-FOUNDATION-003 @spec INBOX-FOUNDATION-004 @spec INBOX-FOUNDATION-009
  # @spec INBOX-FOUNDATION-005 @spec INBOX-FOUNDATION-006
  describe ".call" do
    # @spec AUTO-MERGE-012
    it "does not turn internal technical work into a human merge-approval request" do
      pr = create_merge_approval_pr
      expect(Inbox::MergeApproval.call(pr)).to be_present
      pr.update!(technical_merge_blockers: [ { "key" => "sdk", "reason" => "SDK control fails" } ])

      expect(Inbox::MergeApproval.call(pr)).to be_nil

      pr.update!(labels: [ "paid-hold-review" ])
      expect(Inbox::MergeApproval.call(pr)).to be_present
    end

    # @spec DESIGN-RECONCILIATION-001
    it "returns open design artifact findings as traceability-gap entries" do
      finding = create(:design_artifact_finding, project:, account: account, artifact_path: "docs/rdrs/RDR-063-example.md",
        evidence: [ "No explicit qualified issue links were found" ], covered_at: 2.hours.ago)

      entry = described_class.call(user: user, kind: described_class::TRACEABILITY_GAP_KIND).sole

      expect(entry).to have_attributes(
        id: "#{described_class::TRACEABILITY_GAP_KIND}:#{finding.id}",
        kind: described_class::TRACEABILITY_GAP_KIND,
        project: project,
        issue: nil,
        record: finding,
        waiting_since: finding.created_at,
        tasks: finding.evidence,
        title: "Traceability gap: docs/rdrs/RDR-063-example.md"
      )
    end

    # @spec OPERATOR-INBOX-020 DESIGN-RECONCILIATION-001
    it "excludes informational deferred-state findings even while their status is open" do
      draft = create(:design_artifact_finding, project:, account: account, state: "deferred", status: "open",
        artifact_path: "docs/rdrs/RDR-063.md", evidence: [ "Artifact status is Draft" ])
      superseded = create(:design_artifact_finding, project:, account: account, state: "deferred", status: "open",
        artifact_path: "docs/rdrs/RDR-005.md", evidence: [ "Artifact status is Superseded" ])

      entries = described_class.call(user: user, kind: described_class::TRACEABILITY_GAP_KIND)

      expect(entries.map(&:record)).not_to include(draft, superseded)
    end

    # @spec OPERATOR-INBOX-020
    it "stops resolving informational findings through detail and direct links" do
      draft = create(:design_artifact_finding, project:, account: account, state: "deferred", status: "open",
        evidence: [ "Artifact status is Draft" ])

      entry_id = "#{described_class::TRACEABILITY_GAP_KIND}:#{draft.id}"

      expect(described_class.find_entry(user:, entry_id:)).to be_nil
    end

    # @spec OPERATOR-INBOX-020 DESIGN-RECONCILIATION-001
    it "presents an unverifiable finding as a coverage problem, not a traceability gap" do
      create(:design_artifact_finding, project:, account: account, state: "unverifiable",
        artifact_path: "docs/rdrs/RDR-064.md", evidence: [ "GitHub coverage was incomplete" ])

      entry = described_class.call(user: user, kind: described_class::TRACEABILITY_GAP_KIND).sole

      expect(entry.title).to eq("Coverage unavailable: docs/rdrs/RDR-064.md")
      expect(entry.summary).to include("coverage could not be read")
      expect(entry.summary).not_to include("Traceability gap")
    end

    # @spec OPERATOR-INBOX-020 DESIGN-RECONCILIATION-001
    it "presents unavailable semantic coverage with its factual recovery action" do
      create(:design_artifact_finding, project:, account: account, state: "unverifiable",
        artifact_path: "docs/rdrs/RDR-064.md", evidence: [ DesignArtifactFinding::NO_EXPLICIT_LINKS_EVIDENCE, "Semantic assessment was unavailable" ])

      entry = described_class.call(user: user, kind: described_class::TRACEABILITY_GAP_KIND).sole

      expect(entry.title).to eq("Semantic coverage unavailable: docs/rdrs/RDR-064.md")
      expect(entry.summary).to include("Semantic coverage could not be assessed")
      expect(entry.summary).not_to include("GitHub coverage could not be read")
    end

    # @spec DESIGN-RECONCILIATION-001 OPERATOR-INBOX-020
    it "presents unavailable semantic assessment without claiming GitHub access is broken" do
      evidence = [ "No explicit qualified issue links were found", "Semantic assessment was unavailable" ]
      create(:design_artifact_finding, project:, account:, state: "unverifiable", evidence:)

      entry = described_class.call(user:, kind: described_class::TRACEABILITY_GAP_KIND).sole

      expect(entry.summary).to include("Semantic coverage could not be assessed", "link verified existing work")
      expect(entry.summary).not_to include("restore access")
      expect(entry.tasks).to eq(evidence)
    end

    # @spec DESIGN-RECONCILIATION-001 @spec INBOX-FOUNDATION-006
    it "excludes resolved and unauthorized traceability gaps" do
      resolved = create(:design_artifact_finding, project:, account: account, status: "resolved", resolved_at: Time.current)
      other_user = create(:user, account: create(:account))
      hidden = create(:project, account: other_user.account, created_by: other_user)
      hidden_finding = create(:design_artifact_finding, project: hidden, account: hidden.account)

      entries = described_class.call(user: user, kind: described_class::TRACEABILITY_GAP_KIND)

      expect(entries.map(&:record)).not_to include(resolved, hidden_finding)
    end

    # @spec OPERATOR-INBOX-015
    it "restricts a lane lookup to the requested record while enforcing membership" do
      selected = create_needs_input(body: questions_body)
      create_needs_input(body: questions_body)

      entries = described_class.call(user: user, kind: "clarifying_questions", record_id: selected.id)

      expect(entries.map(&:record)).to eq([ selected ])
      selected.update!(github_state: "closed")
      expect(described_class.call(user: user, kind: "clarifying_questions", record_id: selected.id)).to be_empty
    end

    it "orders entries newest-waiting-first when requested" do
      older = create_needs_input(body: questions_body)
      newer = create_needs_input(body: questions_body)
      older.update_columns(needs_input_since: 2.days.ago)
      newer.update_columns(needs_input_since: 1.day.ago)

      entries = described_class.call(user: user, sort: "newest")

      expect(entries.map(&:record)).to start_with(newer, older)
    end

    it "returns typed entries for clarifying questions, plan reviews, and merge approvals" do
      issue = create_needs_input(body: questions_body)
      review = create_plan_review(project: project, workflow_id: "planning-workflow-1")
      pr = create_merge_approval_pr

      entries = described_class.call(user: user)

      expect(entries.map(&:kind)).to include(
        described_class::CLARIFYING_QUESTIONS_KIND,
        described_class::PLAN_REVIEW_KIND,
        described_class::MERGE_APPROVAL_KIND
      )
      expect_clarifying_entry(entries, issue)
      expect_plan_review_entry(entries, review)
      expect_merge_approval_entry(entries, pr)
    end

    # @spec AUTO-MERGE-009
    it "returns a merge-approval Inbox entry for an unevaluated review-gated PR" do
      project.update!(owner_reviewer_login: nil)
      pr = create(
        :issue,
        :pull_request,
        project: project,
        github_number: 41,
        labels: [ Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL ],
        auto_merge_evaluated_at: nil,
        auto_merge_blockers: nil
      )

      entry = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)
        .find { |candidate| candidate.issue == pr }

      expect(entry).to have_attributes(
        kind: described_class::MERGE_APPROVAL_KIND,
        summary_text: "Human review requested before merging",
        waiting_since: pr.github_updated_at
      )
    end

    # @spec INBOX-FOUNDATION-008
    it "surfaces an explicit review hold when the synced PR phase is still draft" do
      pr = create(
        :issue,
        :pull_request,
        project: project,
        pr_review_phase: "draft",
        labels: [ Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL ],
        auto_merge_evaluated_at: nil,
        auto_merge_blockers: nil
      )

      entry = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND).sole

      expect(entry).to have_attributes(
        issue: pr,
        summary_text: "Human review requested before merging",
        waiting_since: pr.github_updated_at
      )
      expect(pr.reload.pr_review_phase).to eq("draft")
    end

    # @spec INBOX-FOUNDATION-008 LABEL-CONTROL-004
    it "surfaces the local review hold when label integration is ignored" do
      project.update!(label_integration_mode: "ignored")
      pr = create(
        :issue,
        :pull_request,
        project: project,
        pr_review_phase: "draft",
        hold_for_review: true,
        labels: [],
        auto_merge_evaluated_at: nil,
        auto_merge_blockers: nil
      )

      entry = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND).sole

      expect(entry).to have_attributes(issue: pr, summary_text: "Human review requested before merging")
      expect(pr.reload.pr_review_phase).to eq("draft")
    end

    # @spec INBOX-PHASE-RELEVANCE-003
    it "keeps merge approvals accessible in Disabled phases when merge is disabled" do
      FeatureFlags.enable!(:automation_phases, project:)
      project.update!(Automation::PhaseSettings::SETTINGS_KEY => {
        Automation::PhaseSettings::PHASES_KEY => { "merge" => false },
        Automation::PhaseSettings::RELEASE_KEY => false,
        Automation::PhaseSettings::DEPLOYMENT_KEY => false
      })
      pull_request = create_merge_approval_pr(labels: [ Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL ])

      expect(described_class.call(user:, kind: described_class::MERGE_APPROVAL_KIND)).to be_empty
      expect(described_class.call(user:, kind: described_class::MERGE_APPROVAL_KIND,
        scope: described_class::DISABLED_PHASES_SCOPE)).to contain_exactly(have_attributes(issue: pull_request))
    end

    # @spec INBOX-FOUNDATION-011 OPERATOR-INBOX-002K
    it "surfaces a manual merge decision for a clear PR when auto-merge and auto-pick are off" do
      project.update!(auto_merge_mode: "off", auto_pick_enabled: false)
      pr = create(
        :issue,
        :pull_request,
        project: project,
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: snapshot_hash(failed: [], not_evaluated: [])
      )

      entry = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND).sole

      expect(entry).to have_attributes(issue: pr, summary_text: "Manual merge decision required")
      expect(entry.guidance.fetch(:instruction)).to include("Approval alone does not clear this Inbox item")
    end

    # @spec OPERATOR-INBOX-002K
    it "shows the manual merge action after a failed attempt is superseded by a ready PR" do
      project.update!(auto_merge_mode: "off", auto_pick_enabled: false)
      pr = create(:issue, :pull_request, project:, github_number: 46, pr_review_phase: "ready",
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: snapshot_hash(failed: [], not_evaluated: []))
      create(:agent_run, :failed, project:, goal: "create_pr", pull_request_number: pr.github_number,
        completed_at: 1.day.ago)
      create(:agent_run, :completed, project:, goal: "create_pr", pull_request_number: pr.github_number,
        completed_at: Time.current)

      entry = described_class.call(user:, kind: described_class::MERGE_APPROVAL_KIND).sole

      expect(entry).to have_attributes(issue: pr, summary_text: "Manual merge decision required")
      expect(entry.guidance.fetch(:instruction)).to include("Approval alone does not clear this Inbox item")
    end

    # @spec AUTO-MERGE-008 INBOX-FOUNDATION-011 OPERATOR-INBOX-002K
    it "excludes a clear PR with a trusted auto-merge activation" do
      project.update!(auto_merge_mode: "off", auto_pick_enabled: false)
      pr = create(
        :issue,
        :pull_request,
        project: project,
        labels: [ project.feature_activation_label_for("auto_merge") ],
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: snapshot_hash(failed: [], not_evaluated: [])
      )
      allow(Automation::LabelPolicy).to receive(:trusted_user_added_label?)
        .with(project, pr, project.feature_activation_label_for("auto_merge")).and_return(true)

      entries = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)

      expect(entries).to be_empty
    end

    # @spec INBOX-FOUNDATION-011 OPERATOR-INBOX-002K
    it "excludes a human PR when only Dependabot auto-merge is enabled" do
      project.update!(auto_merge_mode: "dependabot_only", auto_pick_enabled: false)
      create(
        :issue,
        :pull_request,
        project: project,
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: snapshot_hash(failed: [ blocker(signal: "owner_approved", reason_code: "owner_approval_missing") ], not_evaluated: [])
      )

      entries = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)

      expect(entries).to be_empty
    end

    # @spec INBOX-FOUNDATION-011 OPERATOR-INBOX-002K
    it "distinguishes review, re-approval, and machine blockers for auto-merge-off PRs" do
      project.update!(auto_merge_mode: "off", auto_pick_enabled: false)
      review_required = create(
        :issue, :pull_request, project: project, github_number: 42,
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: snapshot_hash(failed: [ blocker(signal: "owner_approved", reason_code: "owner_approval_missing") ], not_evaluated: [])
      )
      reapproval_required = create(
        :issue, :pull_request, project: project, github_number: 43,
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: snapshot_hash(failed: [ blocker(signal: "reviews_fresh", reason_code: "stale_approval") ], not_evaluated: [])
      )
      checks_pending = create(
        :issue, :pull_request, project: project, github_number: 44,
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: snapshot_hash(failed: [ blocker(signal: "checks_green", reason_code: "checks_not_green") ], not_evaluated: [])
      )

      entries = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)

      expect(entries.find { |entry| entry.issue == review_required }.summary).to eq("Human review required before manual merge")
      expect(entries.find { |entry| entry.issue == reapproval_required }.summary).to eq("Approval is stale for the current revision")
      expect(entries.map(&:issue)).not_to include(checks_pending)
    end

    # @spec OPERATOR-INBOX-002K
    it "explains stale approval as a manual merge decision when automatic merge is inactive" do
      project.update!(auto_merge_mode: "off", auto_pick_enabled: false)
      create(
        :issue, :pull_request, project: project,
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: snapshot_hash(failed: [ blocker(signal: "reviews_fresh", reason_code: "stale_approval") ], not_evaluated: [])
      )

      guidance = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND).sole.guidance

      expect(guidance).to include(
        heading: "Approval is stale for the current revision",
        automatic_merge_active: false,
        stale_approval: true
      )
      expect(guidance.fetch(:instruction)).to include(
        "GitHub still shows Approved",
        "manual merge decision",
        "Re-approval alone will not cause Paid to merge it"
      )
    end

    # @spec OPERATOR-INBOX-002K
    it "explains a stale approval as a later automatic reevaluation when auto-merge is active" do
      project.update!(auto_merge_mode: "all", auto_pick_enabled: false)
      create(
        :issue, :pull_request, project: project,
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: snapshot_hash(failed: [ blocker(signal: "reviews_fresh", reason_code: "stale_approval") ], not_evaluated: [])
      )

      entry = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND).sole

      expect(entry.guidance).to include(automatic_merge_active: true, stale_approval: true)
      expect(entry.guidance.fetch(:instruction)).to include("reevaluate", "subject to all remaining checks and policy")
      expect(entry.guidance.fetch(:instruction)).not_to include("manual merge decision")
    end

    # @spec OPERATOR-INBOX-002K
    it "explains a review hold as a manual merge decision when automatic merge is inactive" do
      project.update!(auto_merge_mode: "off", auto_pick_enabled: false)
      create(
        :issue, :pull_request, project: project,
        labels: [ Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL ]
      )

      guidance = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND).sole.guidance

      expect(guidance).to include(automatic_merge_active: false)
      expect(guidance.fetch(:instruction)).to include("manual merge decision", "will not merge this pull request automatically")
      expect(guidance.fetch(:instruction)).not_to include("remove the hold")
    end

    it "returns a merge-approval Inbox entry for an ignored-mode local review hold without a blocker snapshot" do # @spec LABEL-CONTROL-004
      project.update!(label_integration_mode: "ignored")
      pr = create(
        :issue,
        :pull_request,
        project: project,
        github_number: 42,
        hold_for_review: true,
        auto_merge_evaluated_at: nil,
        auto_merge_blockers: nil
      )

      entry = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)
        .find { |candidate| candidate.issue == pr }

      expect(entry).to have_attributes(
        kind: described_class::MERGE_APPROVAL_KIND,
        summary_text: "Human review requested before merging",
        waiting_since: pr.github_updated_at
      )
    end

    it "does not use a hold label for an ignored-mode PR without a local review hold" do # @spec LABEL-CONTROL-004
      project.update!(label_integration_mode: "ignored")
      pr = create(
        :issue,
        :pull_request,
        project: project,
        github_number: 43,
        labels: [ Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL ],
        auto_merge_evaluated_at: nil,
        auto_merge_blockers: nil
      )

      entries = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)

      expect(entries.map(&:issue)).not_to include(pr)
    end

    it "routes a stalled draft PR away from merge approval while retaining an explicit human hold" do # @spec OPERATOR-INBOX-002K
      stalled_pr = create_stalled_draft_pr(github_number: 44)
      held_pr = create_stalled_draft_pr(github_number: 45)
      held_pr.update!(labels: [ Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL ])

      entries = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)

      expect(entries.map(&:issue)).not_to include(stalled_pr)
      expect(entries).to contain_exactly(have_attributes(issue: held_pr, summary_text: "Human review requested before merging"))
      expect(stalled_pr.reload.pr_review_phase).to eq("draft")
    end

    it "keeps a stalled draft's source recovery with no duplicate merge decision" do # @spec OPERATOR-INBOX-002M
      source_issue = create_manual_review_issue(github_number: 46,
        reason: "Draft PR #47 stopped before review readiness: Container stopped")
      pull_request = create(:issue, :pull_request, project:, github_number: 47, parent_issue: source_issue,
        pr_review_phase: "draft", last_scanned_head_sha: "a" * 40)
      run = create(:agent_run, :timeout, project:, issue: source_issue, pull_request_number: pull_request.github_number,
        goal: "create_pr", error_message: "Container stopped")

      entries = described_class.call(user: user)

      recovery_entry = entries.find { |entry| entry.kind == described_class::MANUAL_REVIEW_KIND && entry.issue == source_issue }
      expect(recovery_entry.manual_review_recovery).to have_attributes(
        kind: :create_pr, pull_request:, agent_run: run,
        release_condition: "Complete a recovery run and verify the current draft head before marking the pull request ready."
      )
      expect(entries).not_to include(have_attributes(kind: described_class::MERGE_APPROVAL_KIND, issue: pull_request))
    end

    it "replaces source recovery with the merge decision when the draft becomes ready" do # @spec OPERATOR-INBOX-002M
      project.update!(auto_merge_mode: "off", auto_pick_enabled: false)
      source_issue = create_manual_review_issue(github_number: 48,
        reason: "Draft PR #49 stopped before review readiness: Container stopped")
      pull_request = create(:issue, :pull_request, project:, github_number: 49, parent_issue: source_issue,
        pr_review_phase: "draft", awaiting_approval_since: 1.hour.ago, auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: snapshot_hash(
          failed: [ blocker(signal: "owner_approved", reason_code: "owner_approval_missing") ],
          not_evaluated: []
        ))
      failed_run = create(:agent_run, :timeout, project:, issue: source_issue,
        pull_request_number: pull_request.github_number, goal: "create_pr", error_message: "Container stopped")

      pull_request.update!(pr_review_phase: "ready")
      entries = described_class.call(user: user)

      expect(entries).to include(have_attributes(kind: described_class::MERGE_APPROVAL_KIND, issue: pull_request))
      expect(entries).not_to include(have_attributes(kind: described_class::MANUAL_REVIEW_KIND, issue: source_issue))
      expect(source_issue.reload).to have_attributes(paid_state: "completed", manual_review_reason: nil)
      expect(failed_run.reload.status).to eq("timeout")
    end

    %w[ready closed].each_with_index do |endpoint, index|
      # @spec OPERATOR-INBOX-002M
      it "releases source recovery when an unlinked PR becomes #{endpoint}" do
        source_issue = create_manual_review_issue(github_number: 9848 + index * 2,
          reason: "Draft PR ##{9849 + index * 2} stopped before review readiness: Container stopped")
        pull_request = create(:issue, :pull_request, project:, github_number: 9849 + index * 2,
          parent_issue: nil, pr_review_phase: "draft", labels: [ "paid-hold-review" ])
        failed_status = endpoint == "ready" ? :timeout : :retried
        failed_run = create(:agent_run, failed_status, project:, issue: source_issue,
          pull_request_number: pull_request.github_number, goal: "create_pr", error_message: "Container stopped")

        attributes = endpoint == "ready" ? { pr_review_phase: "ready" } : { github_state: "closed" }
        pull_request.update!(attributes)
        entries = described_class.call(user: user)

        expect(source_issue.reload).to have_attributes(paid_state: "completed", manual_review_reason: nil)
        expect(entries).not_to include(have_attributes(kind: described_class::MANUAL_REVIEW_KIND, issue: source_issue))
        expect(failed_run.reload.status).to eq(failed_status.to_s)
        expect(pull_request.reload.labels).to include("paid-hold-review")
      end
    end

    # @spec OPERATOR-INBOX-002M
    it "preserves an unrelated source hold when an unlinked PR reaches ready" do
      source_issue = create_manual_review_issue(github_number: 9854, reason: "Round limit reached.")
      pull_request = create(:issue, :pull_request, project:, github_number: 9855,
        parent_issue: nil, pr_review_phase: "draft")
      failed_run = create(:agent_run, :timeout, project:, issue: source_issue,
        pull_request_number: pull_request.github_number, goal: "create_pr")

      pull_request.update!(pr_review_phase: "ready")

      expect(source_issue.reload).to have_attributes(paid_state: "manual_review", manual_review_reason: "Round limit reached.")
      expect(failed_run.reload.status).to eq("timeout")
    end

    # @spec OPERATOR-INBOX-002B @spec NOTIFICATION-SEVERITY-008
    it "returns typed entries for visible blocking notifications" do
      notification = create_action_required_notification

      entries = described_class.call(user: user, kind: described_class::ACTION_REQUIRED_KIND)

      action_required_entry = entries.find { |entry| entry.record == notification }
      expect(action_required_entry).to have_attributes(
        id: "#{described_class::ACTION_REQUIRED_KIND}:#{notification.id}",
        kind: described_class::ACTION_REQUIRED_KIND,
        project: project,
        waiting_since: notification.created_at,
        summary_text: "Review the quality dashboard and resume manually or adjust thresholds."
      )
      expect(action_required_entry.tasks).to eq([ "Open the quality dashboard", "Resume manually or adjust thresholds" ])
    end

    # @spec OPERATOR-INBOX-002B
    it "uses the notification description when remediation guidance is absent" do
      notification = create(
        :notification,
        :error,
        account: account,
        subject: project,
        source: "review_method_unavailable",
        blocking: true,
        description: "The configured review method could not complete its check.",
        metadata: {}
      )

      entry = described_class.call(user: user, kind: described_class::ACTION_REQUIRED_KIND)
        .find { |candidate| candidate.record == notification }

      expect(entry.summary).to eq("The configured review method could not complete its check.")
    end

    # @spec NOTIFICATION-SEVERITY-011
    it "projects runner-scoped blocking notifications into action_required using the owner's visible project" do
      project
      runner_notification = create(
        :notification,
        :error,
        account: account,
        subject: user.runners.find_by!(runner_key: "claude", auth_type: "subscription"),
        source: "runner_subscription_auth_ineligible",
        blocking: true,
        action_url: "/runners/1/edit",
        title: "Runner auth broken",
        metadata: {
          "recommended_action" => "Re-authenticate this runner in Runner Settings so future runs can authenticate again.",
          "remediation_steps" => [ "Open Runner Settings", "Reconnect the managed credential" ]
        }
      )

      entries = described_class.call(user: user, kind: described_class::ACTION_REQUIRED_KIND)

      action_required_entry = entries.find { |entry| entry.record == runner_notification }
      expect(action_required_entry).to have_attributes(**expected_runner_action_required_entry)
      expect(action_required_entry.tasks).to eq([ "Open Runner Settings", "Reconnect the managed credential" ])
    end

    it "excludes passive code-scanning verification waits from action_required" do # @spec EAGER-QUEUE-016 OPERATOR-INBOX-002B
      issue = create(:issue, project: project, source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE)
      attempt = create(:code_scanning_remediation_attempt, issue: issue, status: "verification_blocked")
      notification = create(:notification, :info, account: account, subject: attempt,
        source: "code_scanning_verification_blocked", blocking: false)

      entries = described_class.call(user: user, kind: described_class::ACTION_REQUIRED_KIND)

      expect(entries.map(&:record)).not_to include(notification)
    end

    it "keeps code-scanning permission errors in action_required" do # @spec EAGER-QUEUE-016 OPERATOR-INBOX-002B
      notification = create(:notification, :error, account: account, subject: project,
        source: "code_scanning_permissions_error", blocking: true)

      entry = described_class.call(user: user, kind: described_class::ACTION_REQUIRED_KIND)
        .find { |candidate| candidate.record == notification }

      expect(entry).to have_attributes(project: project, record: notification)
    end

    it "exposes waiting_since from needs_input_since so a future inbox UI can show waiting age" do
      stamp = 2.days.ago
      issue = create_needs_input(body: questions_body)
      issue.update_columns(needs_input_since: stamp)

      entry = described_class.call(user: user, project: project).find { |candidate| candidate.record == issue }

      expect(entry.waiting_since).to be_within(1.second).of(stamp)
    end

    # @spec OPERATOR-INBOX-011
    it "populates context_markdown from the latest enhancement comment when GitHub is reachable" do
      context_body = <<~COMMENT
        <!-- paid:enhance-issue -->

        ## Clarifying questions

        Need a call before implementation.

        1. What is the expected behavior?

        ## Current context
        - The repo already has a flag toggle.
      COMMENT
      trusted_comment = double(body: context_body, user: double(login: "viamin"))
      allow(github_client).to receive(:issue_comments).and_return([ trusted_comment ])

      issue = create_needs_input(body: questions_body)
      entry = described_class.call(user: user, project: project).find { |candidate| candidate.record == issue }

      expect(entry.context_markdown).to eq(
        "Need a call before implementation.\n\n" \
        "- The repo already has a flag toggle."
      )
    end

    # @spec OPERATOR-INBOX-011
    it "leaves context_markdown nil when the enhancement comment has no context sections" do
      trusted_comment = double(body: questions_body, user: double(login: "viamin"))
      allow(github_client).to receive(:issue_comments).and_return([ trusted_comment ])

      issue = create_needs_input(body: questions_body)
      entry = described_class.call(user: user, project: project).find { |candidate| candidate.record == issue }

      expect(entry.context_markdown).to be_nil
    end

    # @spec OPERATOR-INBOX-011
    it "leaves context_markdown nil when GitHub credentials are missing" do
      issue = create_needs_input(body: questions_body)
      allow(project).to receive(:github_credential_present?).and_return(false)

      entry = described_class.call(user: user, project: project).find { |candidate| candidate.record == issue }

      expect(entry.context_markdown).to be_nil
    end

    # @spec OPERATOR-INBOX-011
    it "swallows transient GitHub errors and leaves context_markdown nil instead of dropping the entry" do
      allow(github_client).to receive(:issue_comments).and_raise(GithubClient::Error, "GitHub unavailable")

      issue = create_needs_input(body: questions_body)
      entries = described_class.call(user: user, project: project)
      entry = entries.find { |candidate| candidate.record == issue }

      expect(entry).to be_present
      expect(entry.context_markdown).to be_nil
    end

    # @spec OPERATOR-INBOX-011
    # The inbox view only renders the context panel for the selected entry,
    # so the queue must not pre-fetch context for every clarifying-question
    # row. Reusing `ClarifyingQuestions::Load`'s per-instance memoization
    # across entries would not help either — each entry has a different
    # `issue.github_number`, so the per-Load `@issue_comments` cache is cold
    # for every row and a fresh `issue_comments` API call would fire per
    # entry. The fix lives on `Entry#context_markdown` as a deferred
    # accessor; this spec pins the behavior so future refactors don't
    # regress to eager fetching.
    it "does not fetch issue comments until a clarifying-question entry's context_markdown is read" do
      3.times { |index| create_needs_input(github_number: 10 + index, body: questions_body) }

      described_class.call(user: user, project: project)

      expect(github_client).not_to have_received(:issue_comments)
    end

    # @spec OPERATOR-INBOX-011
    # Once the selected entry asks for its `context_markdown`, fetch the
    # comments exactly once for that issue. Multiple reads of the same
    # entry's accessor (the view calls `.present?` and renders the body)
    # must not trigger a second GitHub round-trip.
    it "fetches issue comments at most once per selected entry, even when context_markdown is read repeatedly" do
      issue = create_needs_input(github_number: 10, body: questions_body)
      trusted_comment = double(body: questions_body, user: double(login: "viamin"))
      allow(github_client).to receive(:issue_comments).and_return([ trusted_comment ])

      entry = described_class.call(user: user, project: project).find { |candidate| candidate.record == issue }

      3.times { entry.context_markdown }

      expect(github_client).to have_received(:issue_comments).once
    end

    # @spec OPERATOR-INBOX-011
    # The queue still resolves non-selected clarifying-question entries
    # without ever touching `issue_comments` — confirms the deferred
    # accessor pattern applies to every row, not just the one the view
    # happens to render.
    it "leaves context_markdown unfetched for non-selected clarifying-question entries" do
      first = create_needs_input(github_number: 10, body: questions_body)
      second = create_needs_input(github_number: 20, body: questions_body)
      third = create_needs_input(github_number: 30, body: questions_body)

      entries = described_class.call(user: user, project: project)

      expect(github_client).not_to have_received(:issue_comments)
      expect(entries.map(&:record)).to contain_exactly(first, second, third)
      expect(entries.map(&:context_markdown)).to all(be_nil)
    end

    it "uses locally persisted needs_input_questions for create_feature issues" do
      feature_issue = create_needs_input(
        github_number: 20,
        body: "Need dark mode",
        needs_input_questions: [
          "What is the desired behavior?",
          "What constraints must be respected?"
        ]
      )

      entries = described_class.call(user: user, project: project)

      feature_entry = entries.find { |entry| entry.issue == feature_issue }
      expect(feature_entry.questions).to eq([
        "What is the desired behavior?",
        "What constraints must be respected?"
      ])
    end

    # @spec OPERATOR-INBOX-025
    it "uses concise question text in the summary for structured questions" do
      feature_issue = create_needs_input(
        github_number: 21,
        body: "Need export caching",
        needs_input_questions: [
          {
            "question" => "Which cache should exports use?",
            "choices" => [
              { "label" => "Redis", "detail" => "Shared cache" },
              { "label" => "Postgres", "detail" => "Persistent rows" }
            ]
          }
        ]
      )

      entry = described_class.call(user: user, project: project).find { |item| item.issue == feature_issue }

      expect(entry.summary).to eq("Which cache should exports use?")
    end

    # @spec QUIET-MODE-011 @spec OPERATOR-INBOX-025
    context "when the body carries a quiet-mode questions section" do
      let(:structured_question) do
        {
          "question" => "Which cache should exports use?",
          "choices" => [
            { "label" => "Redis", "detail" => "Shared cache" },
            { "label" => "Postgres", "detail" => "Persistent rows" }
          ],
          "recommendation" => "Redis",
          "evidence_references" => [ "app/jobs/export_job.rb:12" ]
        }
      end
      let(:sectioned_issue) do
        digest = ClarifyingQuestions::DescriptionSection.digest_for([ structured_question["question"] ])
        create_needs_input(
          github_number: 22,
          body: <<~BODY,
            Need export caching

            <!-- paid:clarifying-questions -->
            ## Clarifying questions

            <!-- paid:clarifying-questions-digest:#{digest} -->
            1. #{structured_question["question"]}
               - ( ) Redis) Shared cache
               - ( ) Postgres) Persistent rows
            <!-- /paid:clarifying-questions -->
          BODY
          needs_input_questions: [ structured_question ]
        )
      end

      it "reconciles body-section questions with the stored structured payload" do
        issue = sectioned_issue

        entry = described_class.call(user: user, project: project).find { |item| item.issue == issue }

        expect(entry.questions).to eq([ structured_question ])
      end
    end

    it "skips questionless issues until sync repairs them" do
      questionless = create_needs_input(github_number: 9, body: "Needs manual retry")
      answerable = create_needs_input(github_number: 10, body: questions_body)

      entries = described_class.call(user: user, project: project)

      expect(entries.map(&:issue)).to include(answerable)
      expect(entries.map(&:issue)).not_to include(questionless)
    end

    it "filters to plan reviews when kind: plan_review is requested" do
      create_needs_input(body: questions_body)
      review = create_plan_review(project: project, workflow_id: "planning-workflow-1")

      entries = described_class.call(user: user, kind: described_class::PLAN_REVIEW_KIND)

      expect(entries.map(&:record)).to eq([ review ])
    end

    it "filters to merge approvals when kind: merge_approval is requested" do
      create_needs_input(body: questions_body)
      create_plan_review(project: project, workflow_id: "planning-workflow-1")
      pr = create_merge_approval_pr

      entries = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)

      expect(entries.map(&:record)).to eq([ pr ])
    end

    # @spec INTENT-CONFORMANCE-006
    it "filters to intent_conformance when kind: intent_conformance is requested" do
      create_needs_input(body: questions_body)
      pr = create_intent_conformance_pr

      entries = described_class.call(user: user, kind: described_class::INTENT_CONFORMANCE_KIND)

      expect(entries.map(&:issue)).to eq([ pr ])
      entry = entries.first
      expect(entry.id).to eq("#{described_class::INTENT_CONFORMANCE_KIND}:#{pr.id}")
      expect(entry.summary).to include("changes approved behavior")
    end

    it "filters to action_required when kind: action_required is requested" do
      create_needs_input(body: questions_body)
      create_plan_review(project: project, workflow_id: "planning-workflow-1")
      notification = create(:notification, :error, account: account, subject: project, blocking: true)

      entries = described_class.call(user: user, kind: described_class::ACTION_REQUIRED_KIND)

      expect(entries.map(&:record)).to eq([ notification ])
    end

    # @spec OPERATOR-INBOX-002C
    it "filters to escalated_pr when kind: escalated_pr is requested" do
      create_needs_input(body: questions_body)
      create_plan_review(project: project, workflow_id: "planning-workflow-1")
      escalated = create_escalated_pr(github_number: 90)

      entries = described_class.call(user: user, kind: described_class::ESCALATED_PR_KIND)

      expect(entries.map(&:issue)).to eq([ escalated ])
    end

    # @spec OPERATOR-INBOX-002C
    it "returns typed entries for escalated pull requests" do
      pr = create_escalated_pr(
        github_number: 91,
        draft_review_count: 12,
        pr_followup_count: 8,
        pr_escalation_started_at: 2.days.ago
      )

      entries = described_class.call(user: user, kind: described_class::ESCALATED_PR_KIND)

      entry = entries.find { |candidate| candidate.issue == pr }
      expect(entry).to have_attributes(
        id: "#{described_class::ESCALATED_PR_KIND}:#{pr.id}",
        kind: described_class::ESCALATED_PR_KIND,
        project: project,
        issue: pr
      )
      expect(entry.waiting_since).to be_within(1.second).of(2.days.ago)
      expect(entry.record).to be_a(Inbox::EscalatedPullRequests::Entry)
      expect(entry.record.counters.map(&:name)).to contain_exactly(:draft_review_count, :pr_followup_count)
      expect(entry.summary).to eq("Failure streak")
    end

    # @spec OPERATOR-INBOX-002C
    it "directs an awaiting_approval escalation entry differently from an agent-failure escalation" do
      awaiting = create_escalated_pr(github_number: 92, reason: Issue::PR_ESCALATION_REASON_AWAITING_APPROVAL)

      entries = described_class.call(user: user, kind: described_class::ESCALATED_PR_KIND)

      entry = entries.find { |candidate| candidate.issue == awaiting }
      expect(entry.record.reason).to eq(Issue::PR_ESCALATION_REASON_AWAITING_APPROVAL)
      expect(entry.summary).to eq("Awaiting approval")
    end

    # @spec OPERATOR-INBOX-002D
    it "filters to manual_review when kind: manual_review is requested" do
      create_needs_input(body: questions_body)
      parked = create_manual_review_issue(github_number: 94)

      entries = described_class.call(user: user, kind: described_class::MANUAL_REVIEW_KIND)

      expect(entries.map(&:issue)).to eq([ parked ])
    end

    # @spec OPERATOR-INBOX-002D @spec ISSUE-ENHANCEMENT-012
    it "returns typed entries for manual_review issues, showing the reason and durable age" do
      freeze_time = 3.days.ago
      issue = travel_to(freeze_time) { create_manual_review_issue(github_number: 95, reason: "Structured output was invalid.") }

      entries = described_class.call(user: user, kind: described_class::MANUAL_REVIEW_KIND)

      entry = entries.find { |candidate| candidate.issue == issue }
      expect(entry).to have_attributes(
        id: "#{described_class::MANUAL_REVIEW_KIND}:#{issue.id}",
        kind: described_class::MANUAL_REVIEW_KIND,
        project: project,
        issue: issue
      )
      expect(entry.waiting_since).to be_within(1.second).of(freeze_time)
      expect(entry.summary).to eq("Structured output was invalid.")
      expect(entry.questions).to eq([])
    end

    # @spec OPERATOR-INBOX-002D @spec ISSUE-ENHANCEMENT-011
    it "surfaces a manual_review issue's preserved terminal-round clarifying questions" do
      issue = create_manual_review_issue(
        github_number: 100,
        reason: "Paid has reached the configured limit of 3 enhancement re-evaluation rounds for this issue.",
        needs_input_questions: [ "Which events should be recorded?" ]
      )

      entries = described_class.call(user: user, kind: described_class::MANUAL_REVIEW_KIND)

      entry = entries.find { |candidate| candidate.issue == issue }
      expect(entry.questions).to eq([ "Which events should be recorded?" ])
    end

    # @spec OPERATOR-INBOX-002D
    it "excludes closed manual_review issues" do
      create_manual_review_issue(github_number: 96, github_state: "closed")

      entries = described_class.call(user: user, kind: described_class::MANUAL_REVIEW_KIND)

      expect(entries).to be_empty
    end

    # @spec OPERATOR-INBOX-002D @spec ISSUE-ENHANCEMENT-011
    it "drops the manual_review entry once queuing an enhancement run moves the issue out of manual_review" do
      issue = create_manual_review_issue(github_number: 99)
      expect(described_class.call(user: user, kind: described_class::MANUAL_REVIEW_KIND)).to be_present

      issue.update!(paid_state: "in_progress")

      expect(described_class.call(user: user, kind: described_class::MANUAL_REVIEW_KIND)).to be_empty
    end

    # @spec OPERATOR-INBOX-002C
    it "keeps a PR in the inbox, as escalated_pr, when an awaiting_approval escalation fires on a merge_approval entry" do
      pr = create_merge_approval_pr(github_number: 93)
      expect(described_class.call(user: user).map(&:issue)).to include(pr)

      pr.update!(pr_review_phase: "escalated", pr_escalation_reason: Issue::PR_ESCALATION_REASON_AWAITING_APPROVAL)

      entries = described_class.call(user: user)
      entry = entries.find { |candidate| candidate.issue == pr }
      expect(entry.kind).to eq(described_class::ESCALATED_PR_KIND)
    end

    # @spec FEATURE-APPROVAL-020
    it "excludes discovering work that is awaiting an automated clarity assessment" do
      create(:feature_intent, project: project, status: "discovering", criteria_clarity_state: "pending")

      entries = described_class.call(user: user, kind: described_class::FEATURE_DECISION_KIND)

      expect(entries).to be_empty
    end

    # @spec FEATURE-APPROVAL-020
    it "keeps an intent with an open human decision in the action Inbox" do
      feature_intent = create(:feature_intent, project: project, status: "discovering", criteria_clarity_state: "pending")
      create(:feature_intent_decision, feature_intent: feature_intent, kind: "question")

      entries = described_class.call(user: user, kind: described_class::FEATURE_DECISION_KIND)

      expect(entries.map(&:record)).to include(feature_intent)
    end

    # @spec CONFIDENCE-DELIVERY-016
    it "admits confidence-driven work only for a concrete human decision" do
      feature_intent = create(:feature_intent, :confidence_driven, project: project, status: "design_open")
      issue = create(:issue, project: project)
      create(:feature_intent_issue, feature_intent: feature_intent, issue: issue, readiness_mapping: {})

      expect(described_class.call(user: user, kind: described_class::FEATURE_DECISION_KIND)).not_to include(have_attributes(record: feature_intent))

      create(:feature_intent_decision, feature_intent: feature_intent, kind: "question")

      expect(described_class.call(user: user, kind: described_class::FEATURE_DECISION_KIND)).to include(have_attributes(record: feature_intent))
    end

    # @spec FEATURE-APPROVAL-013
    it "keeps an approved intent with a stale required design PR in the action Inbox" do
      feature_intent = create(:feature_intent, :approved_waiting_for_merge, project: project)
      create(:feature_intent_design_pr, :stale, feature_intent: feature_intent)

      entries = described_class.call(user: user, kind: described_class::FEATURE_DECISION_KIND)

      expect(entries.map(&:record)).to include(feature_intent)
    end

    # @spec FEATURE-APPROVAL-013
    it "returns a feature_decision entry for an open feature intent" do
      feature_intent = create(:feature_intent, :ready_for_approval, project: project, title: "Bulk CSV export")

      entries = described_class.call(user: user, kind: described_class::FEATURE_DECISION_KIND)

      entry = entries.find { |candidate| candidate.record == feature_intent }
      expect(entry).to have_attributes(
        id: "#{described_class::FEATURE_DECISION_KIND}:#{feature_intent.id}",
        kind: described_class::FEATURE_DECISION_KIND,
        project: project,
        issue: nil,
        title: "Bulk CSV export"
      )
      expect(entry.summary).to eq("Ready for approval.")
    end

    # @spec FEATURE-APPROVAL-013
    it "excludes released, revising, and cancelled feature intents" do
      create(:feature_intent, project: project, status: "released")
      create(:feature_intent, project: project, status: "revising")
      create(:feature_intent, project: project, status: "cancelled")

      entries = described_class.call(user: user, kind: described_class::FEATURE_DECISION_KIND)

      expect(entries).to be_empty
    end

    # @spec FEATURE-APPROVAL-013
    it "surfaces feature_decision entries even when the project's auto-pick is off" do
      planning_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true)
      feature_intent = create(:feature_intent, :ready_for_approval, project: planning_project)

      entries = described_class.call(user: user, kind: described_class::FEATURE_DECISION_KIND)

      expect(entries.map(&:record)).to include(feature_intent)
    end

    # @spec INBOX-FOUNDATION-012
    it "applies a multi-project union to policy-scoped lanes" do
      selected_project = create(:project, account:, created_by: user, owner: "acme", repo: "selected")
      excluded_project = create(:project, account:, created_by: user, owner: "acme", repo: "excluded")
      selected_feature = create(:feature_intent, :ready_for_approval, project: project)
      other_feature = create(:feature_intent, :ready_for_approval, project: selected_project)
      create(:feature_intent, :ready_for_approval, project: excluded_project)
      selected_change = create(:change_intent, :draft, project: project)
      other_change = create(:change_intent, :draft, project: selected_project)
      create(:change_intent, :draft, project: excluded_project)

      entries = described_class.call(
        user:,
        projects: [ project, selected_project ],
        kinds: [ described_class::FEATURE_DECISION_KIND, described_class::CHANGE_INTENT_DRAFT_KIND ]
      )

      expect(entries.map(&:record)).to contain_exactly(selected_feature, other_feature, selected_change, other_change)
    end

    # @spec INBOX-FOUNDATION-012
    it "applies a multi-project union to the notification lane" do
      selected_project = create(:project, account:, created_by: user, owner: "acme", repo: "selected")
      excluded_project = create(:project, account:, created_by: user, owner: "acme", repo: "excluded")
      selected = create_action_required_notification(subject: project)
      other = create_action_required_notification(subject: selected_project)
      create_action_required_notification(subject: excluded_project)

      entries = described_class.call(user:, projects: [ project, selected_project ], kind: described_class::ACTION_REQUIRED_KIND)

      expect(entries.map(&:record)).to contain_exactly(selected, other)
    end

    # @spec OPERATOR-INBOX-002E
    it "filters to retry_limited when kind: retry_limited is requested" do
      create_needs_input(body: questions_body)
      parked = create_retry_limited_issue(github_number: 100)

      entries = described_class.call(user: user, kind: described_class::RETRY_LIMITED_KIND)

      expect(entries.map(&:issue)).to eq([ parked ])
    end

    # @spec OPERATOR-INBOX-002E
    it "returns typed entries for retry-limited issues, exposing the abandon reason and waiting timestamp" do
      freeze_time = 2.days.ago
      issue = create_retry_limited_issue(
        github_number: 101,
        reason: "All available runners reached the per-issue retry cap (3) after repeated failures and were excluded: claude, codex.",
        abandoned_at: freeze_time
      )

      entries = described_class.call(user: user, kind: described_class::RETRY_LIMITED_KIND)

      entry = entries.find { |candidate| candidate.issue == issue }
      expect(entry).to have_attributes(
        id: "#{described_class::RETRY_LIMITED_KIND}:#{issue.id}",
        kind: described_class::RETRY_LIMITED_KIND,
        project: project,
        issue: issue
      )
      expect(entry.waiting_since).to be_within(1.second).of(freeze_time)
      expect(entry.summary).to include("All available runners reached the per-issue retry cap (3)")
    end

    # @spec OPERATOR-INBOX-002E
    it "exposes push_permission_abandoned? issues under the same retry_limited kind with their abandon reason" do
      issue = create(
        :issue,
        project: project,
        github_number: 102,
        runner_retry_abandoned_at: 1.hour.ago,
        runner_retry_abandon_reason: "#{Issue::PUSH_PERMISSION_ABANDON_PREFIX} missing workflows permission"
      )

      entries = described_class.call(user: user, kind: described_class::RETRY_LIMITED_KIND)

      entry = entries.find { |candidate| candidate.issue == issue }
      expect(entry).not_to be_nil
      expect(entry.summary).to eq("#{Issue::PUSH_PERMISSION_ABANDON_PREFIX} missing workflows permission")
      expect(entry.issue.push_permission_abandoned?).to be(true)
    end

    # @spec OPERATOR-INBOX-002E
    it "excludes closed retry-limited issues" do
      gated = create_retry_limited_issue(github_number: 103)
      create_retry_limited_issue(github_number: 104, github_state: "closed")

      entries = described_class.call(user: user, kind: described_class::RETRY_LIMITED_KIND)

      expect(entries.map(&:issue)).to eq([ gated ])
    end

    # @spec OPERATOR-INBOX-002E @spec INBOX-FOUNDATION-006
    it "includes retry_limited entries even when the project's auto-pick is off, excluding other accounts' projects" do
      auto_pick_off_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true)
      other_user = create(:user, account: create(:account))
      other_account_project = create(:project, account: other_user.account, created_by: other_user, active: true)
      visible_despite_auto_pick_off = create_retry_limited_issue(github_number: 105, project: auto_pick_off_project)
      out_of_scope = create_retry_limited_issue(github_number: 106, project: other_account_project)

      entries = described_class.call(user: user, kind: described_class::RETRY_LIMITED_KIND)

      expect(entries.map(&:issue)).to include(visible_despite_auto_pick_off)
      expect(entries.map(&:issue)).not_to include(out_of_scope)
    end

    # @spec OPERATOR-INBOX-002E
    it "clears the entry once a successful manual run clears the abandonment flag" do
      issue = create_retry_limited_issue(github_number: 106)
      expect(described_class.call(user: user, kind: described_class::RETRY_LIMITED_KIND)).to be_present

      issue.clear_runner_retry_abandonment!

      expect(described_class.call(user: user, kind: described_class::RETRY_LIMITED_KIND)).to be_empty
    end

    # @spec OPERATOR-INBOX-002E
    it "includes retry_limited entries in the unscoped call alongside the other kinds" do
      parked = create_retry_limited_issue(github_number: 107)

      entries = described_class.call(user: user)

      expect(entries.map(&:kind)).to include(described_class::RETRY_LIMITED_KIND)
      expect(entries.map(&:issue)).to include(parked)
    end

    # @spec OPERATOR-INBOX-002J
    it "returns a test_review_pending entry for a TDD test-review-gated draft PR" do
      pr = create_tdd_test_review_pr(github_number: 110, github_updated_at: 2.hours.ago)

      entry = described_class.call(user: user, kind: described_class::TEST_REVIEW_PENDING_KIND).sole

      expect(entry).to have_attributes(
        id: "#{described_class::TEST_REVIEW_PENDING_KIND}:#{pr.id}",
        kind: described_class::TEST_REVIEW_PENDING_KIND,
        project: project,
        issue: pr,
        record: pr,
        waiting_since: pr.github_updated_at,
        questions: [],
        tasks: [],
        action_url: pr.github_url
      )
      expect(entry.summary).to be_present
    end

    # @spec OPERATOR-INBOX-002J
    it "includes restarted-phase test-review PRs but not ready, merged, closed, or unlabeled ones" do
      waiting_draft = create_tdd_test_review_pr(github_number: 111)
      waiting_restarted = create_tdd_test_review_pr(github_number: 112, pr_review_phase: "restarted")
      create_tdd_test_review_pr(github_number: 113, pr_review_phase: "ready")
      create_tdd_test_review_pr(github_number: 114, pr_review_phase: "merged")
      create_tdd_test_review_pr(github_number: 115, github_state: "closed")
      create(:issue, :pull_request, project: project, github_number: 116, pr_review_phase: "draft")

      entries = described_class.call(user: user, kind: described_class::TEST_REVIEW_PENDING_KIND)

      expect(entries.map(&:issue)).to contain_exactly(waiting_draft, waiting_restarted)
    end

    # @spec OPERATOR-INBOX-002J
    it "clears the entry when a verdict label replaces paid-tests-ready-for-review" do
      pr = create_tdd_test_review_pr(github_number: 117)
      expect(described_class.call(user: user, kind: described_class::TEST_REVIEW_PENDING_KIND)).to be_present

      pr.update!(labels: pr.labels - [ described_class::TDD_TESTS_READY_FOR_REVIEW_LABEL ] + [ "paid-tests-approved" ])

      expect(described_class.call(user: user, kind: described_class::TEST_REVIEW_PENDING_KIND)).to be_empty
    end

    # @spec OPERATOR-INBOX-002J @spec INBOX-FOUNDATION-006
    # Reproduces #4221: viamin/Forager-iOS (auto_pick_enabled: false) has
    # draft PRs waiting on a human test-review verdict; disabling auto-pick
    # must not hide them from the operator.
    it "includes test_review_pending entries even when the project's auto-pick is off" do
      auto_pick_off_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true)
      pr = create_tdd_test_review_pr(github_number: 118, project: auto_pick_off_project)

      entries = described_class.call(user: user, kind: described_class::TEST_REVIEW_PENDING_KIND)

      expect(entries.map(&:issue)).to eq([ pr ])
    end

    # @spec OPERATOR-INBOX-002J
    it "excludes test-review PRs on projects from other accounts" do
      other_user = create(:user, account: create(:account))
      other_account_project = create(:project, account: other_user.account, created_by: other_user, active: true)
      create_tdd_test_review_pr(github_number: 119, project: other_account_project)

      entries = described_class.call(user: user, kind: described_class::TEST_REVIEW_PENDING_KIND)

      expect(entries).to be_empty
    end

    # @spec OPERATOR-INBOX-002J
    it "orders test_review_pending entries oldest-waiting-first" do
      newer = create_tdd_test_review_pr(github_number: 119, github_updated_at: 1.hour.ago)
      older = create_tdd_test_review_pr(github_number: 120, github_updated_at: 1.day.ago)

      entries = described_class.call(user: user, kind: described_class::TEST_REVIEW_PENDING_KIND)

      expect(entries.map(&:issue)).to eq([ older, newer ])
    end

    # @spec OPERATOR-INBOX-002J
    it "includes test_review_pending entries in the unscoped call alongside the other kinds" do
      pr = create_tdd_test_review_pr(github_number: 121)

      entries = described_class.call(user: user)

      expect(entries.map(&:kind)).to include(described_class::TEST_REVIEW_PENDING_KIND)
      expect(entries.map(&:issue)).to include(pr)
    end

    # @spec CHANGE-INTENT-INBOX-001
    it "returns change_intent_draft entries for draft and requested_changes Change Intents" do
      draft = create(:change_intent, :draft, project: project, title: "Sliding window over token bucket")
      changes = create(:change_intent, status: "requested_changes", project: project,
        title: "Prefer Redis-only rate limiting",
        requested_changes_at: 1.hour.ago,
        requested_changes_reason: "Mention the auth middleware layout.")
      create(:change_intent, status: "active", project: project, title: "Already active")

      entries = described_class.call(user: user, kind: described_class::CHANGE_INTENT_DRAFT_KIND)

      expect(entries.map(&:record)).to contain_exactly(draft, changes)
      expect(entries.find { |entry| entry.record == draft }).to have_attributes(
        kind: described_class::CHANGE_INTENT_DRAFT_KIND,
        project: project,
        title: "Sliding window over token bucket"
      )
    end

    # @spec CHANGE-INTENT-INBOX-001
    it "uses requested_changes_at for waiting_since when the draft was reviewed" do
      requested_at = 3.days.ago
      change_intent = travel_to(2.days.ago) do
        create(:change_intent, :draft, project: project, title: "First review")
      end
      change_intent.update!(status: "requested_changes", requested_changes_at: requested_at,
        requested_changes_reason: "Tighten the constraints.")

      entry = described_class.call(user: user, kind: described_class::CHANGE_INTENT_DRAFT_KIND).sole

      expect(entry.waiting_since).to be_within(1.second).of(requested_at)
    end

    # @spec CHANGE-INTENT-INBOX-001
    it "includes change_intent_draft entries in the unscoped call alongside the other kinds" do
      draft = create(:change_intent, :draft, project: project, title: "Sliding window over token bucket")

      entries = described_class.call(user: user)

      expect(entries.map(&:kind)).to include(described_class::CHANGE_INTENT_DRAFT_KIND)
      expect(entries.map(&:record)).to include(draft)
    end

    # @spec CHANGE-INTENT-INBOX-001
    it "excludes active, superseded, and reverted Change Intent Records" do
      create(:change_intent, status: "active", project: project, title: "Already active")
      superseded_source = create(:change_intent, status: "active", project: project, title: "Superseded source")
      superseded_source.supersede!(create(:change_intent, project: project, title: "Replacement"))
      reverted = create(:change_intent, status: "active", project: project, title: "Reverted later")
      reverted.revert!

      entries = described_class.call(user: user, kind: described_class::CHANGE_INTENT_DRAFT_KIND)

      expect(entries).to be_empty
    end

    # @spec CHANGE-INTENT-INBOX-001
    it "hides change_intent_draft entries from projects the user cannot see" do
      visible = create(:change_intent, :draft, project: project, title: "Visible draft")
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
      create(:change_intent, :draft, project: hidden_project, title: "Hidden draft")

      entries = described_class.call(user: user, kind: described_class::CHANGE_INTENT_DRAFT_KIND)

      expect(entries.map(&:record)).to contain_exactly(visible)
    end

    # @spec CHANGE-INTENT-INBOX-001
    it "narrows change_intent_draft entries to the scoped project" do
      scoped = create(:change_intent, :draft, project: project, title: "Scoped draft")
      create(
        :change_intent, :draft,
        project: create(:project, account: account, created_by: user, auto_pick_enabled: true, active: true, owner: "acme", repo: "delta"),
        title: "Other draft"
      )

      entries = described_class.call(user: user, project: project, kind: described_class::CHANGE_INTENT_DRAFT_KIND)

      expect(entries.map(&:record)).to eq([ scoped ])
    end

    # @spec PARTIAL-CLOSEOUT-002 @spec OPERATOR-INBOX-002H
    it "filters to partial_closeout when kind: partial_closeout is requested" do
      stalled = create_partial_closeout_issue(github_number: 200)

      entries = described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND)

      expect(entries.map(&:issue)).to eq([ stalled ])
    end

    # @spec PARTIAL-CLOSEOUT-002 @spec OPERATOR-INBOX-002H
    it "returns typed entries exposing the blocking reason and evidence waiting timestamp" do
      issue = create_partial_closeout_issue(github_number: 201)

      entries = described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND)

      entry = entries.find { |candidate| candidate.issue == issue }
      expect(entry).to have_attributes(
        id: "#{described_class::PARTIAL_CLOSEOUT_KIND}:#{issue.id}",
        kind: described_class::PARTIAL_CLOSEOUT_KIND,
        project: project,
        issue: issue
      )
      expect(entry.summary).to include("#14")
      expect(entry.waiting_since).to be_present
    end

    # @spec OPERATOR-INBOX-027
    it "leaves prerequisite dependencies unloaded for the list" do
      issue = create_partial_closeout_issue(github_number: 202)
      prerequisite = create(:issue, project:, github_number: 203)
      create(:issue_dependency, issue:, depends_on_issue: prerequisite)

      entry = described_class.call(user:, kind: described_class::PARTIAL_CLOSEOUT_KIND).find { |candidate| candidate.issue == issue }

      expect(entry.issue.association(:issue_dependencies)).not_to be_loaded
    end

    # @spec PARTIAL-CLOSEOUT-002 @spec OPERATOR-INBOX-002H
    it "surfaces no-code terminal evidence under the same lane" do
      issue = create(:issue, project: project, github_number: 202, paid_state: "completed", no_code_required_at: 2.hours.ago)

      entries = described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND)

      expect(entries.map(&:issue)).to include(issue)
    end

    # @spec PARTIAL-CLOSEOUT-002 — operator holds and other lanes are not stalls
    it "excludes paused, skip-labeled, needs-input, manual-review, and retry-abandoned issues" do
      paused = create_partial_closeout_issue(github_number: 203)
      paused.update_columns(paused: true)

      skip_label = project.effective_auto_pick_skip_labels.first
      skip_labeled = create_partial_closeout_issue(github_number: 204)
      skip_labeled.update!(labels: [ skip_label ])

      needs_input = create_partial_closeout_issue(github_number: 205, paid_state: "needs_input")
      manual_review = create_partial_closeout_issue(github_number: 206, paid_state: "manual_review")
      retry_limited = create_partial_closeout_issue(github_number: 207, runner_retry_abandoned_at: 1.hour.ago,
        runner_retry_abandon_reason: "retry cap")

      entries = described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND)

      expect(entries.map(&:issue)).not_to include(paused, skip_labeled, needs_input, manual_review, retry_limited)
    end

    # @spec PARTIAL-CLOSEOUT-002 — an epic that re-armed under AUTO-PICK-QUEUE-010 is not stalled
    it "excludes a re-auditable epic whose prerequisite work resolved after its terminal audit" do
      epic = create(:issue, project: project, github_number: 208, labels: [ "epic" ], no_code_required_at: 3.days.ago)
      child = create(:issue, project: project, github_number: 209, parent_issue_id: epic.id,
        parent_issue_linked_at: 1.day.ago, github_state: "closed", closed_at: 1.day.ago)

      entries = described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND)

      expect(entries.map(&:issue)).not_to include(epic)
    end

    # @spec PARTIAL-CLOSEOUT-002 — an open continuation request means work is in flight
    it "clears the entry while a continuation request is open and re-arms after the run finished without new evidence" do
      issue = create_partial_closeout_issue(github_number: 210)
      create(:issue_continuation_request, issue: issue, project: project, requested_by: user)

      expect(described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND)).to be_empty

      IssueContinuationRequest.open_for_issue(issue).update!(status: "consumed", closed_at: Time.current)

      expect(described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND).map(&:issue)).to eq([ issue ])
    end

    # @spec PARTIAL-CLOSEOUT-006 @spec PARTIAL-CLOSEOUT-037
    it "keeps an accepted issue in the lane until GitHub closure is observed" do
      issue = create_partial_closeout_issue(github_number: 211)
      accept_closeout(issue)

      expect(described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND).map(&:issue)).to eq([ issue ])

      issue.update!(github_state: "closed", closed_at: Time.current)

      expect(described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND)).to be_empty
    end

    # @spec PARTIAL-CLOSEOUT-002 — closed issues stay out
    it "excludes closed issues and pull requests" do
      stalled = create_partial_closeout_issue(github_number: 212)
      create_partial_closeout_issue(github_number: 213, github_state: "closed", closed_at: Time.current)

      entries = described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND)

      expect(entries.map(&:issue)).to eq([ stalled ])
    end

    # @spec PARTIAL-CLOSEOUT-002 @spec INBOX-FOUNDATION-006
    it "includes partial_closeout entries even when the project's auto-pick is off, excluding other accounts' projects" do
      auto_pick_off_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true)
      other_user = create(:user, account: create(:account))
      other_account_project = create(:project, account: other_user.account, created_by: other_user, active: true)
      visible_despite_auto_pick_off = create_partial_closeout_issue(github_number: 214, project: auto_pick_off_project)
      out_of_scope = create_partial_closeout_issue(github_number: 215, project: other_account_project)

      entries = described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND)

      expect(entries.map(&:issue)).to include(visible_despite_auto_pick_off)
      expect(entries.map(&:issue)).not_to include(out_of_scope)
    end

    # @spec PARTIAL-CLOSEOUT-002 @spec OPERATOR-INBOX-002H
    it "includes partial_closeout entries in the unscoped call alongside the other kinds" do
      stalled = create_partial_closeout_issue(github_number: 215)

      entries = described_class.call(user: user)

      expect(entries.map(&:kind)).to include(described_class::PARTIAL_CLOSEOUT_KIND)
      expect(entries.map(&:issue)).to include(stalled)
    end

    # @spec PARTIAL-CLOSEOUT-026
    it "batch-preloads partial-closeout status inputs instead of querying per candidate" do
      create_partial_closeout_issue(github_number: 216, merged_pr_number: 2160)
      single_row_queries = count_queries do
        described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND)
      end

      create_partial_closeout_issue(github_number: 217, merged_pr_number: 2170)
      create_partial_closeout_issue(github_number: 218, merged_pr_number: 2180)
      multi_row_queries = count_queries do
        described_class.call(user: user, kind: described_class::PARTIAL_CLOSEOUT_KIND)
      end

      expect(multi_row_queries).to eq(single_row_queries)
    end

    # @spec OPERATOR-INBOX-002K
    it "batch-preloads merge-approval entries instead of querying per PR" do
      create_merge_approval_pr(github_number: 219)
      single_row_queries = count_queries do
        described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)
      end

      create_merge_approval_pr(github_number: 220)
      create_merge_approval_pr(github_number: 221)
      multi_row_queries = count_queries do
        described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)
      end

      expect(multi_row_queries).to eq(single_row_queries)
    end

    # @spec OPERATOR-INBOX-002K MAIN-CI-008
    it "batch-loads enabled recovery state instead of querying per merge-approval PR" do
      project.update!(review_settings: project.review_settings.merge("main_ci_recovery" => {
        "enabled" => true, "required_workflows" => [ ".github/workflows/ci.yml" ], "executor_revision" => "e" * 40
      }))
      MainCiState.create!(project: project, account: project.account, status: "healthy", verified_sha: "b" * 40)
      create_merge_approval_pr(github_number: 226)
      single_row_queries = count_queries do
        described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)
      end

      create_merge_approval_pr(github_number: 227)
      create_merge_approval_pr(github_number: 228)
      multi_row_queries = count_queries do
        described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)
      end

      expect(multi_row_queries).to eq(single_row_queries)
    end

    # @spec OPERATOR-INBOX-022
    it "preloads project audit data separately from issue lane rows" do
      project.update!(log_data: { "audit_history" => "x" * 100_000 })
      create_needs_input(body: questions_body)
      create_manual_review_issue(github_number: 221)
      create_retry_limited_issue(github_number: 222)
      create_tdd_test_review_pr(github_number: 223)
      create_merge_approval_pr(github_number: 224)
      create_intent_conformance_pr(github_number: 225)

      issue_lane_kinds.each do |kind|
        issue_query = capture_queries { described_class.call(user:, kind:) }
          .find { |sql| sql.match?(/\ASELECT "issues"\.\*(?:,| FROM)/) }

        expect(issue_query).to be_present
        expect(issue_query).not_to include("\"projects\".\"log_data\"")
      end
    end

    # @spec OPERATOR-INBOX-022
    it "preloads feature-decision inputs separately from authorized feature rows" do
      project.update!(log_data: { "audit_history" => "x" * 100_000 })
      feature = create_feature_decision_feature
      entries = nil

      queries = capture_queries do
        entries = described_class.call(user:, kind: described_class::FEATURE_DECISION_KIND)
      end
      feature_query = queries.find { |sql| sql.start_with?('SELECT "feature_intents".') }

      expect(entries.map(&:record)).to eq([ feature ])
      expect(entries.sole.project).to eq(project)
      expect(entries.sole.project.owner).to eq(project.owner)
      expect(feature_query).to include('INNER JOIN "projects"')
      expect(feature_query).not_to include('"projects"."log_data"', "LEFT OUTER JOIN")
    end

    # @spec FEATURE-APPROVAL-013 @spec CONFIDENCE-DELIVERY-016
    it "batch-preloads feature-decision readiness inputs instead of querying per row" do
      create(:feature_intent, :approved_waiting_for_merge, project: project)
      create_feature_decision_feature
      create_confidence_feature_decision_feature
      single_row_queries = count_queries do
        described_class.call(user: user, kind: described_class::FEATURE_DECISION_KIND)
      end

      create(:feature_intent, :approved_waiting_for_merge, project: project)
      create(:feature_intent, :approved_waiting_for_merge, project: project)
      create_feature_decision_feature
      create_feature_decision_feature
      create_confidence_feature_decision_feature
      create_confidence_feature_decision_feature
      multi_row_queries = count_queries do
        described_class.call(user: user, kind: described_class::FEATURE_DECISION_KIND)
      end

      expect(multi_row_queries).to eq(single_row_queries)
    end

    it "excludes plan reviews that are no longer open" do
      review_issue = create(:issue, project: project)
      create_plan_review(project: project, issue: review_issue, workflow_id: "planning-workflow-1", plan_data: {})
      create(
        :decomposition_decision,
        project: project,
        issue: review_issue,
        workflow_id: "planning-workflow-1",
        decision_key: "planning-workflow-1:plan_review:approved",
        decision_type: "planning_outcome",
        outcome: "plan_review_approved"
      )

      entries = described_class.call(user: user, kind: described_class::PLAN_REVIEW_KIND)

      expect(entries).to be_empty
    end

    it "does not include PRs whose blockers are not approval-only" do
      create_merge_approval_pr(github_number: 10)
      failing_checks = create_merge_approval_pr(github_number: 20)
      unresolved_dependencies = create_merge_approval_pr(github_number: 30)

      failing_checks.update!(
        auto_merge_blockers: snapshot_hash(
          failed: [ blocker(signal: "checks_green", reason_code: "checks_not_green") ],
          not_evaluated: []
        )
      )
      unresolved_dependencies.update!(
        auto_merge_blockers: snapshot_hash(
          failed: [ blocker(signal: "owner_approved", reason_code: "owner_approval_missing") ],
          not_evaluated: [ blocker(signal: "dependencies_resolved", status: "not_evaluated", reason_code: "dependencies_unresolved") ]
        )
      )

      entries = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)

      expect(entries.map(&:record)).to contain_exactly(project.issues.find_by!(github_number: 10))
    end

    it "excludes non-blocking and inactive notifications from action_required" do
      blocking = create(:notification, :error, account: account, subject: project, blocking: true)
      create(:notification, :error, account: account, subject: project, source: "quota_error", blocking: false)
      create(:notification, :error, :resolved, account: account, subject: project, source: "resolved_blocking", blocking: true)
      create(:notification, :error, :dismissed, account: account, subject: project, source: "dismissed_blocking", blocking: true)

      entries = described_class.call(user: user, kind: described_class::ACTION_REQUIRED_KIND)

      expect(entries.map(&:record)).to eq([ blocking ])
    end

    # @spec OPERATOR-INBOX-002B
    it "excludes blocking notifications whose subject does not resolve to a project" do
      blocking = create(:notification, :error, account: account, subject: project, blocking: true)
      create(:notification, :error, account: account, subject: account, source: "account_level_blocking", blocking: true)

      entries = described_class.call(user: user, kind: described_class::ACTION_REQUIRED_KIND)

      expect(entries.map(&:record)).to eq([ blocking ])
    end

    # @spec OPERATOR-INBOX-002B
    it "links action_required entries for existing-PR agent runs to the source PR, not the originating issue" do
      originating_issue = create(:issue, project: project, github_number: 5)
      pull_request = create(:issue, :pull_request, project: project, github_number: 42)
      agent_run = create(:agent_run, :existing_pr, project: project, issue: originating_issue,
        source_pull_request_number: 42)
      notification = create(:notification, :error, account: account, subject: agent_run,
        source: "guardrail_token_budget", blocking: true)

      entries = described_class.call(user: user, kind: described_class::ACTION_REQUIRED_KIND)

      action_required_entry = entries.find { |entry| entry.record == notification }
      expect(action_required_entry.issue).to eq(pull_request)
    end

    # @spec OPERATOR-INBOX-002B
    it "batch-preloads project and source PR lookups for action_required entries instead of querying per row" do
      create_agent_run_blocking_notification(github_number: 100, source_pull_request_number: 101)
      single_row_queries = count_queries do
        described_class.call(user: user, kind: described_class::ACTION_REQUIRED_KIND)
      end

      create_agent_run_blocking_notification(github_number: 200, source_pull_request_number: 201)
      create_agent_run_blocking_notification(github_number: 300, source_pull_request_number: 301)
      multi_row_queries = count_queries do
        described_class.call(user: user, kind: described_class::ACTION_REQUIRED_KIND)
      end

      expect(multi_row_queries).to eq(single_row_queries)
    end
  end

  describe "ordering" do
    # @spec INBOX-FOUNDATION-004
    it "orders clarifying-question entries oldest-waiting-first by needs_input_since, NULLS LAST" do
      newest = create_needs_input(github_number: 30, body: questions_body)
      oldest = create_needs_input(github_number: 10, body: questions_body)
      middle = create_needs_input(github_number: 20, body: questions_body)
      newest.update_columns(needs_input_since: 1.hour.ago)
      oldest.update_columns(needs_input_since: 3.hours.ago)
      middle.update_columns(needs_input_since: 2.hours.ago)

      order = described_class.call(
        user: user,
        project: project,
        kind: described_class::CLARIFYING_QUESTIONS_KIND
      ).map(&:issue)

      expect(order).to eq([ oldest, middle, newest ])
    end

    it "sorts rows with NULL needs_input_since after rows with a timestamp" do
      with_time = create_needs_input(github_number: 20, body: questions_body)
      without_time = create_needs_input(github_number: 10, body: questions_body)
      with_time.update_columns(needs_input_since: 2.hours.ago)
      without_time.update_columns(needs_input_since: nil)

      order = described_class.call(
        user: user,
        project: project,
        kind: described_class::CLARIFYING_QUESTIONS_KIND
      ).map(&:issue)

      expect(order).to eq([ with_time, without_time ])
    end

    it "tiebreaks by owner, repo, github_number, and id when waiting_since is identical" do
      same_time = Time.current
      first = create_needs_input(github_number: 30, body: questions_body)
      second = create_needs_input(github_number: 10, body: questions_body)
      third = create_needs_input(github_number: 20, body: questions_body)
      [ first, second, third ].each { |issue| issue.update_columns(needs_input_since: same_time) }

      order = described_class.call(
        user: user,
        project: project,
        kind: described_class::CLARIFYING_QUESTIONS_KIND
      ).map(&:issue)

      expect(order).to eq([ second, third, first ])
    end

    it "orders mixed inbox entries by waiting_since with NULL clarifying timestamps last" do
      clarifying = create_needs_input(github_number: 10, body: questions_body)
      clarifying.update_columns(needs_input_since: nil)
      review = create_plan_review(project: project, workflow_id: "planning-workflow-1")
      approval = create_merge_approval_pr(github_number: 30, waiting_since: 2.days.ago)

      order = described_class.call(user: user).map(&:record)

      expect(order).to eq([ approval, review, clarifying ])
    end

    # @spec OPERATOR-INBOX-002C
    it "orders escalated-pr entries oldest-stopped-first alongside other kinds" do
      create_merge_approval_pr(github_number: 30, waiting_since: 2.days.ago)
      escalated = create_escalated_pr(github_number: 40, pr_escalation_started_at: 4.days.ago)

      first_entry = described_class.call(user: user).first

      expect(first_entry.issue).to eq(escalated)
    end
  end

  describe "including PRs" do
    # @spec INBOX-FOUNDATION-005
    it "includes pull requests alongside issues for clarifying-question entries" do
      issue = create_needs_input(github_number: 10, body: questions_body)
      pr = create(:issue, :needs_input, :pull_request, project: project, github_number: 20, body: questions_body)

      entries = described_class.call(
        user: user,
        project: project,
        kind: described_class::CLARIFYING_QUESTIONS_KIND
      )

      expect(entries.map(&:issue)).to contain_exactly(issue, pr)
    end
  end

  describe "scoping" do
    # @spec INBOX-FOUNDATION-006
    it "returns clarifying-question entries regardless of auto-pick enablement, excluding other accounts' projects" do
      auto_pick_off_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true)
      other_user = create(:user, account: create(:account))
      other_account_project = create(:project, account: other_user.account, created_by: other_user, active: true)
      in_scope = create_needs_input(github_number: 10, body: questions_body)
      visible_despite_auto_pick_off = create_needs_input(github_number: 20, project: auto_pick_off_project, body: questions_body)
      out_of_scope = create_needs_input(github_number: 21, project: other_account_project, body: questions_body)

      entries = described_class.call(user: user, kind: described_class::CLARIFYING_QUESTIONS_KIND)

      expect(entries.map(&:issue)).to include(in_scope, visible_despite_auto_pick_off)
      expect(entries.map(&:issue)).not_to include(out_of_scope)
    end

    it "narrows to a single project when project: is provided" do
      scoped_issue = create_needs_input(github_number: 10, body: questions_body)
      scoped_review = create_plan_review(project: project, workflow_id: "planning-workflow-1")
      scoped_notification = create(:notification, :error, account: account, subject: project, source: "action_required_alpha", blocking: true)
      other_project = create(
        :project,
        account: account,
        created_by: user,
        auto_pick_enabled: true,
        active: true,
        owner: "acme",
        repo: "beta"
      )
      create_needs_input(github_number: 11, project: other_project, body: questions_body)
      create_plan_review(project: other_project, workflow_id: "planning-workflow-2")
      other_notification = create(:notification, :error, account: account, subject: other_project, source: "action_required_beta", blocking: true)

      entries = described_class.call(user: user, project: project)

      expect(entries.map(&:record)).to include(scoped_issue, scoped_review, scoped_notification)
      expect(entries.map(&:record)).not_to include(other_notification)
    end

    # @spec OPERATOR-INBOX-002C
    it "returns escalated-pr entries regardless of auto-pick enablement, excluding other accounts' projects" do
      auto_pick_off_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true)
      other_user = create(:user, account: create(:account))
      other_account_project = create(:project, account: other_user.account, created_by: other_user, active: true)
      in_scope = create_escalated_pr(github_number: 50)
      visible_despite_auto_pick_off = create_escalated_pr(github_number: 51, project: auto_pick_off_project)
      out_of_scope = create_escalated_pr(github_number: 52, project: other_account_project)

      entries = described_class.call(user: user, kind: described_class::ESCALATED_PR_KIND)

      expect(entries.map(&:issue)).to include(in_scope, visible_despite_auto_pick_off)
      expect(entries.map(&:issue)).not_to include(out_of_scope)
    end

    # @spec OPERATOR-INBOX-002D
    it "returns manual_review entries regardless of auto-pick enablement, excluding other accounts' projects" do
      auto_pick_off_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true)
      other_user = create(:user, account: create(:account))
      other_account_project = create(:project, account: other_user.account, created_by: other_user, active: true)
      in_scope = create_manual_review_issue(github_number: 97)
      visible_despite_auto_pick_off = create_manual_review_issue(github_number: 98, project: auto_pick_off_project)
      out_of_scope = create_manual_review_issue(github_number: 99, project: other_account_project)

      entries = described_class.call(user: user, kind: described_class::MANUAL_REVIEW_KIND)

      expect(entries.map(&:issue)).to include(in_scope, visible_despite_auto_pick_off)
      expect(entries.map(&:issue)).not_to include(out_of_scope)
    end

    # @spec INBOX-FOUNDATION-006
    it "returns merge_approval entries regardless of auto-pick enablement, excluding other accounts' projects" do
      auto_pick_off_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true, auto_merge_mode: "all", owner_reviewer_login: "viamin")
      other_user = create(:user, account: create(:account))
      other_account_project = create(:project, account: other_user.account, created_by: other_user, active: true, auto_merge_mode: "all", owner_reviewer_login: "viamin")
      visible_despite_auto_pick_off = create_merge_approval_pr(github_number: 60).tap { |pr| pr.update!(project: auto_pick_off_project) }
      out_of_scope = create_merge_approval_pr(github_number: 61).tap { |pr| pr.update!(project: other_account_project) }

      entries = described_class.call(user: user, kind: described_class::MERGE_APPROVAL_KIND)

      expect(entries.map(&:issue)).to include(visible_despite_auto_pick_off)
      expect(entries.map(&:issue)).not_to include(out_of_scope)
    end

    # @spec INTENT-CONFORMANCE-006 @spec INBOX-FOUNDATION-006
    it "returns intent_conformance entries regardless of auto-pick enablement, excluding other accounts' projects" do
      auto_pick_off_project = create(:project, account: account, created_by: user, auto_pick_enabled: false, active: true, auto_merge_mode: "all")
      other_user = create(:user, account: create(:account))
      other_account_project = create(:project, account: other_user.account, created_by: other_user, active: true, auto_merge_mode: "all")
      visible_despite_auto_pick_off = create_intent_conformance_pr(github_number: 62).tap { |pr| pr.update!(project: auto_pick_off_project) }
      out_of_scope = create_intent_conformance_pr(github_number: 63).tap { |pr| pr.update!(project: other_account_project) }

      entries = described_class.call(user: user, kind: described_class::INTENT_CONFORMANCE_KIND)

      expect(entries.map(&:issue)).to include(visible_despite_auto_pick_off)
      expect(entries.map(&:issue)).not_to include(out_of_scope)
    end

    # @spec OPERATOR-INBOX-002C
    it "narrows escalated-pr entries to a single project when project: is provided" do
      scoped_escalated = create_escalated_pr(github_number: 80)
      other_project = create(
        :project,
        account: account,
        created_by: user,
        auto_pick_enabled: true,
        active: true,
        owner: "acme",
        repo: "delta"
      )
      create(
        :issue,
        :pull_request,
        project: other_project,
        github_number: 81,
        pr_review_phase: "escalated",
        pr_escalation_reason: Issue::PR_ESCALATION_REASON_FAILURE_STREAK
      )

      entries = described_class.call(user: user, project: project, kind: described_class::ESCALATED_PR_KIND)

      expect(entries.map(&:issue)).to eq([ scoped_escalated ])
    end

    it "excludes clarifying-question projects from other accounts" do
      other_user = create(:user, account: create(:account))
      other_account_project = create(
        :project,
        account: other_user.account,
        created_by: other_user,
        auto_pick_enabled: true,
        active: true
      )
      create_needs_input(github_number: 20, project: other_account_project, body: questions_body)
      mine = create_needs_input(github_number: 10, body: questions_body)

      entries = described_class.call(user: user, kind: described_class::CLARIFYING_QUESTIONS_KIND)

      expect(entries.map(&:issue)).to contain_exactly(mine)
    end
  end

  def create_needs_input(overrides = {})
    defaults = { project: project, github_number: 10 }
    create(:issue, :needs_input, **defaults.merge(overrides))
  end

  def create_plan_review(project:, workflow_id:, issue: create(:issue, project: project), plan_data: nil)
    create(
      :decomposition_decision,
      project: project,
      issue: issue,
      workflow_id: workflow_id,
      decision_key: "#{workflow_id}:plan_review:pending",
      decision_type: "planning_outcome",
      outcome: "plan_pending_review",
      plan_data: plan_data || { "tasks" => [ { "title" => "Task 1", "description" => "Do the thing" } ] }
    )
  end

  def create_merge_approval_pr(github_number: 40, waiting_since: 2.hours.ago, blockers: nil, labels: [])
    create(
      :issue,
      :pull_request,
      project: project,
      github_number: github_number,
      github_updated_at: waiting_since,
      labels: labels,
      awaiting_approval_since: waiting_since,
      auto_merge_evaluated_at: Time.current,
      auto_merge_blockers: blockers || snapshot_hash(
        failed: [ blocker(signal: "owner_approved", reason_code: "owner_approval_missing") ],
        not_evaluated: []
      )
    )
  end

  def create_stalled_draft_pr(github_number:, completed_at: Time.current)
    pr = create(:issue, :pull_request, project: project, github_number: github_number,
      pr_review_phase: "draft", labels: [], auto_merge_evaluated_at: nil, auto_merge_blockers: nil)
    create(:agent_run, :timeout, project: project, pull_request_number: pr.github_number,
      goal: "create_pr", completed_at: completed_at)
    pr
  end

  def create_intent_conformance_pr(github_number: 50)
    issue = create(
      :issue,
      :pull_request,
      project: project,
      github_number: github_number,
      last_scanned_head_sha: "sha1",
      auto_merge_evaluated_at: Time.current,
      auto_merge_blockers: snapshot_hash(
        failed: [ blocker(signal: "intent_conformance_ok", reason_code: "intent_conformance_blocked") ],
        not_evaluated: []
      )
    )
    create(:intent_conformance_verdict, :material_drift, issue: issue, pr_head_sha: "sha1")
    issue
  end

  def create_escalated_pr(github_number:, reason: Issue::PR_ESCALATION_REASON_FAILURE_STREAK, **attrs)
    create(
      :issue,
      :pull_request,
      project: project,
      github_number: github_number,
      pr_review_phase: "escalated",
      pr_escalation_reason: reason,
      labels: [ "paid-generated", "paid-automation", "paid-escalated" ],
      **attrs
    )
  end

  def create_manual_review_issue(github_number:, reason: "Round limit reached.", **attrs)
    create(
      :issue,
      project: project,
      github_number: github_number,
      paid_state: "manual_review",
      manual_review_reason: reason,
      **attrs
    )
  end

  def create_retry_limited_issue(github_number:, reason: "All available runners reached the per-issue retry cap (3).", abandoned_at: 1.hour.ago, **attrs)
    create(
      :issue,
      project: project,
      github_number: github_number,
      runner_retry_abandoned_at: abandoned_at,
      runner_retry_abandon_reason: reason,
      **attrs
    )
  end

  # A draft PR parked at the TDD red-phase gate: open, draft/restarted, and
  # carrying paid-tests-ready-for-review (OPERATOR-INBOX-002J).
  def create_tdd_test_review_pr(github_number:, pr_review_phase: "draft", **attrs)
    create(
      :issue,
      :pull_request,
      project: project,
      github_number: github_number,
      pr_review_phase: pr_review_phase,
      labels: [ "paid-generated", "paid-automation", described_class::TDD_TESTS_READY_FOR_REVIEW_LABEL ],
      **attrs
    )
  end

  # An agent run carrying the recorder-owned verification setup observation the
  # setup Inbox detail renders (PROJECT-READINESS-012).
  def create_run_with_setup_observation(project:, reason:, revision:, observed_at:, created_at:)
    run = create(:agent_run, project:, status: "failed", created_at:)
    observation = {
      "reason" => reason,
      "agent_run_id" => run.id,
      "checkout_revision" => revision,
      "observed_at" => observed_at
    }
    run.update!(verification_result: { "reason" => reason, "readiness_observation" => observation })
    run
  end

  # An open issue with a merged partial PR (no closing reference) linked via
  # parent_issue_id — the canonical partial-closeout stall from #4120.
  def create_partial_closeout_issue(github_number:, merged_pr_number: 14, **attrs)
    issue_project = attrs.delete(:project) || project
    issue = create(:issue, project: issue_project, github_number: github_number, paid_state: "in_progress", **attrs)
    create(
      :issue,
      :pull_request,
      project: issue_project,
      github_number: merged_pr_number,
      github_state: "closed",
      pr_review_phase: "merged",
      parent_issue_id: issue.id,
      created_at: 2.days.ago
    )
    issue
  end

  def accept_closeout(issue)
    run = create(:agent_run, :completed, project: issue.project, issue: issue)
    run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(run, {
      "criteria" => [ { "criterion" => "the work", "state" => "satisfied" } ], "gaps" => []
    }) })
  end

  # A feature intent exercising every deterministic readiness blocker (open
  # question, unconfirmed inferred decision, stale required design PR) so the
  # batch-preload query-count test walks the full ApprovalReadiness path.
  def create_feature_decision_feature
    feature_intent = create(:feature_intent, :ready_for_approval, project: project)
    create(:feature_intent_decision, feature_intent: feature_intent, kind: "question")
    create(:feature_intent_decision, :inferred_decision, feature_intent: feature_intent)
    create(:feature_intent_design_pr, :stale, feature_intent: feature_intent)
    feature_intent
  end

  def create_confidence_feature_decision_feature
    feature_intent = create(:feature_intent, :confidence_driven, project: project)
    issue = create(:issue, project: project)
    issue_link = create(:feature_intent_issue, feature_intent: feature_intent, issue: issue)
    create(:feature_intent_issue_prerequisite_mapping, feature_intent_issue: issue_link)
    create(:feature_intent_decision, feature_intent: feature_intent, kind: "question")
    feature_intent
  end

  def create_agent_run_blocking_notification(github_number:, source_pull_request_number:)
    originating_issue = create(:issue, project: project, github_number: github_number)
    create(:issue, :pull_request, project: project, github_number: source_pull_request_number)
    agent_run = create(:agent_run, :existing_pr, project: project, issue: originating_issue,
      source_pull_request_number: source_pull_request_number)
    create(:notification, :error, account: account, subject: agent_run,
      source: "guardrail_token_budget", blocking: true)
  end

  def create_action_required_notification(subject: project, source: "quality_auto_resume_cooldown")
    create(
      :notification,
      :error,
      account: account,
      subject: subject,
      source: source,
      blocking: true,
      title: "Quality pause requires manual review",
      metadata: {
        "recommended_action" => "Review the quality dashboard and resume manually or adjust thresholds.",
        "remediation_steps" => [ "Open the quality dashboard", "Resume manually or adjust thresholds" ]
      }
    )
  end

  def expected_runner_action_required_entry
    {
      project: project,
      issue: nil,
      action_url: "/runners/1/edit",
      summary_text: "Re-authenticate this runner in Runner Settings so future runs can authenticate again."
    }
  end

  def snapshot_hash(failed:, not_evaluated:)
    { "failed" => failed, "not_evaluated" => not_evaluated }
  end

  def blocker(signal:, reason_code:, status: "failed")
    {
      "signal" => signal,
      "status" => status,
      "reason_code" => reason_code,
      "sanitized_message" => "#{signal} is blocking auto-merge",
      "next_action" => "Resolve #{reason_code}"
    }
  end

  def expect_clarifying_entry(entries, issue)
    clarifying_entry = entries.find { |entry| entry.record == issue }

    expect(clarifying_entry).to have_attributes(
      id: "#{described_class::CLARIFYING_QUESTIONS_KIND}:#{issue.id}",
      kind: described_class::CLARIFYING_QUESTIONS_KIND,
      project: project,
      issue: issue,
      questions: [ "What is the expected behavior?" ],
      tasks: []
    )
  end

  def expect_plan_review_entry(entries, review)
    plan_review_entry = entries.find { |entry| entry.record == review }

    expect(plan_review_entry).to have_attributes(
      id: "#{described_class::PLAN_REVIEW_KIND}:#{review.id}",
      kind: described_class::PLAN_REVIEW_KIND,
      project: project,
      issue: review.issue,
      tasks: [ { "title" => "Task 1", "description" => "Do the thing" } ],
      questions: []
    )
  end

  def expect_merge_approval_entry(entries, pr)
    approval_entry = entries.find { |entry| entry.record == pr }

    expect(approval_entry).to have_attributes(
      id: "#{described_class::MERGE_APPROVAL_KIND}:#{pr.id}",
      kind: described_class::MERGE_APPROVAL_KIND,
      project: project,
      issue: pr,
      tasks: [],
      questions: [],
      waiting_since: pr.awaiting_approval_since
    )
    expect(approval_entry.summary).to eq("Waiting for owner approval")
  end
  describe "project setup pending Inbox lane" do
    # @spec PROJECT-READINESS-005
    it "shows a strict-TDD project with its persisted gaps even when auto-pick is disabled" do
      account = create(:account)
      user = create(:user, account: account)
      project = create(:project, account:, created_by: user, auto_pick_enabled: false, tdd_mode: "strict",
        readiness_gaps: [ { "kind" => "missing_ci", "description" => "CI is required.", "evidence" => { "checked_paths" => [ ".github/workflows" ] } } ],
        readiness_evaluated_at: 1.hour.ago)

      entry = described_class.call(user:, kind: described_class::PROJECT_SETUP_PENDING_KIND).sole

      expect(entry).to have_attributes(project:, issue: nil, record: project, tasks: [ "CI is required." ])
      expect(entry).to be_project_setup_pending
      expect(entry.action_url).to eq(Rails.application.routes.url_helpers.edit_project_path(project))
    end

    it "does not show a satisfied project" do
      account = create(:account)
      user = create(:user, account: account)
      create(:project, account:, created_by: user, tdd_mode: "strict", readiness_gaps: [])

      expect(described_class.call(user:, kind: described_class::PROJECT_SETUP_PENDING_KIND)).to be_empty
    end

    it "surfaces the newest matching verification setup observation" do # @spec PROJECT-READINESS-012
      account = create(:account)
      user = create(:user, account: account)
      project = create(:project, account:, created_by: user, tdd_mode: "off",
        screenshot_settings: { "verification_enabled" => true },
        readiness_gaps: [ { "kind" => "app_start_command_unavailable", "description" => "Start the app." } ])
      create_run_with_setup_observation(project:, reason: "app_start_command_unavailable", revision: "stale-sha",
        observed_at: 1.hour.ago.iso8601, created_at: 1.hour.ago)
      newest = create_run_with_setup_observation(project:, reason: "app_start_command_unavailable",
        revision: "target-sha", observed_at: Time.current.iso8601, created_at: 3.hours.ago)

      entry = described_class.call(user:, kind: described_class::PROJECT_SETUP_PENDING_KIND).sole

      expect(entry.latest_verification_setup_observation)
        .to include("checkout_revision" => "target-sha", "agent_run_id" => newest.id)
    end
  end

  describe "unlinked recovery scope" do
    it "preserves recovery holds belonging to another project" do # @spec OPERATOR-INBOX-002M
      pull_request = create(:issue, :pull_request, project:, github_number: 9861,
        parent_issue: nil, pr_review_phase: "draft")
      other_project = create(:project, account:, created_by: user)
      reason = "Draft PR #9861 stopped before review readiness: Container stopped"
      source_issue = create(:issue, project: other_project, paid_state: "manual_review", manual_review_reason: reason)
      create(:agent_run, :timeout, project: other_project, issue: source_issue,
        pull_request_number: pull_request.github_number, goal: "create_pr")

      pull_request.update!(pr_review_phase: "ready")
      Inbox::ReconcileManualReviewRecovery.call(pull_request:)

      expect(source_issue.reload).to have_attributes(paid_state: "manual_review", manual_review_reason: reason)
    end

    it "releases each matching source recovery hold for the ready PR" do # @spec OPERATOR-INBOX-002M
      pull_request = create(:issue, :pull_request, project:, github_number: 9862,
        parent_issue: nil, pr_review_phase: "draft")
      reason = "Draft PR #9862 stopped before review readiness: Container stopped"
      sources = [ 9863, 9864 ].map { |number| create_manual_review_issue(github_number: number, reason:) }
      runs = sources.zip([ :timeout, :retried ]).map do |source, status|
        create(:agent_run, status, project:, issue: source, pull_request_number: pull_request.github_number, goal: "create_pr", error_message: "Container stopped")
      end

      pull_request.update!(pr_review_phase: "ready")

      expect(sources.map(&:reload)).to all(have_attributes(paid_state: "completed", manual_review_reason: nil))
      expect(runs.map { |run| run.reload.status }).to eq(%w[timeout retried])
    end
  end
end
