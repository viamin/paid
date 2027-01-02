# frozen_string_literal: true

require "rails_helper"

# @spec INBOX-FOUNDATION-010
RSpec.describe Inbox::Availability do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:questions_body) do
    <<~BODY
      <!-- paid:enhance-issue -->

      ## Clarifying questions
      1. What is the expected behavior?
    BODY
  end
  let(:project_a) do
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
  let(:project_b) do
    create(
      :project,
      account: account,
      created_by: user,
      auto_pick_enabled: true,
      active: true,
      owner: "acme",
      repo: "beta"
    )
  end

  describe "#kind_counts and #available_kinds" do
    # @spec INBOX-FOUNDATION-010 @spec INBOX-PHASE-RELEVANCE-005
    it "derives removed-scope options and counts from removed requests" do
      create(:issue, :needs_input, project: project_a, body: questions_body)
      entry = Inbox::Queue.call(user: user).sole
      Inbox::Removals::Remove.call(entry:, user: user)

      availability = described_class.call(user: user, scope: Inbox::Queue::REMOVED_SCOPE)

      expect(availability.kind_counts[Inbox::Queue::CLARIFYING_QUESTIONS_KIND]).to eq(1)
      expect(availability.available_projects).to contain_exactly(project_a)
      expect(availability.project_counts[project_a.id]).to eq(1)
    end

    # @spec INBOX-FOUNDATION-010 @spec INBOX-PHASE-RELEVANCE-005
    it "derives disabled-phase options and counts from disabled requests" do
      FeatureFlags.enable!(:automation_phases, project: project_a)
      project_a.update!(
        Automation::PhaseSettings::SETTINGS_KEY => {
          Automation::PhaseSettings::PHASES_KEY => { "issue_preparation" => false },
          Automation::PhaseSettings::RELEASE_KEY => false,
          Automation::PhaseSettings::DEPLOYMENT_KEY => false
        }
      )
      create(:issue, :needs_input, project: project_a, body: questions_body)

      availability = described_class.call(user: user, scope: Inbox::Queue::DISABLED_PHASES_SCOPE)

      expect(availability.kind_counts[Inbox::Queue::CLARIFYING_QUESTIONS_KIND]).to eq(1)
      expect(availability.available_projects).to contain_exactly(project_a)
      expect(availability.project_counts[project_a.id]).to eq(1)
    end

    # @spec INBOX-PHASE-RELEVANCE-009
    it "excludes personally removed requests while the phase rollout is off" do
      allow(GithubClient).to receive(:new).and_return(instance_double(GithubClient, issue_comments: []))
      create(:issue, :needs_input, project: project_a, body: questions_body)
      entry = Inbox::Queue.call(user: user).first

      Inbox::Removals::Remove.call(entry:, user: user)

      availability = described_class.call(user: user)
      expect(availability.total_count).to eq(0)
      expect(availability.available_projects).to be_empty
    end

    # @spec OPERATOR-INBOX-016
    it "derives counts and projects from supplied entries without database queries" do
      create(:issue, :needs_input, project: project_a, body: questions_body)
      entries = Inbox::Queue.call(user: user)
      queries = []
      subscriber = ->(*args) { queries << ActiveSupport::Notifications::Event.new(*args).payload[:sql] }

      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        availability = described_class.call(user: user, entries: entries)
        expect(availability.available_projects.map(&:id)).to eq([ project_a.id ])
        expect(availability.kind_counts["clarifying_questions"]).to eq(1)
        expect(availability.total_count).to eq(entries.size)
      end

      expect(queries).to be_empty
    end

    it "counts entries per kind across visible projects and hides kinds with nothing waiting" do
      create(:issue, :needs_input, project: project_a, body: questions_body)
      create(:issue, :needs_input, project: project_b, body: questions_body)
      create(:issue, project: project_a, paid_state: "manual_review", manual_review_reason: "Round limit reached.")

      availability = described_class.call(user: user)

      expect(availability.kind_counts[Inbox::Queue::CLARIFYING_QUESTIONS_KIND]).to eq(2)
      expect(availability.kind_counts[Inbox::Queue::MANUAL_REVIEW_KIND]).to eq(1)
      expect(availability.available_kinds).to contain_exactly(
        Inbox::Queue::CLARIFYING_QUESTIONS_KIND, Inbox::Queue::MANUAL_REVIEW_KIND
      )
    end

    it "agrees with the queue and badge on stalled partial closeouts" do # @spec PARTIAL-CLOSEOUT-002
      issue = create(:issue, project: project_a, github_number: 300, paid_state: "in_progress")
      create(
        :issue,
        :pull_request,
        project: project_a,
        github_number: 301,
        github_state: "closed",
        parent_issue_id: issue.id,
        pr_review_phase: "merged"
      )

      queue_count = Inbox::Queue.call(user: user, kind: Inbox::Queue::PARTIAL_CLOSEOUT_KIND).size
      badge_count = Inbox::Count.call(user: user)
      availability_count = described_class.call(user: user).kind_counts[Inbox::Queue::PARTIAL_CLOSEOUT_KIND]

      expect([ queue_count, badge_count, availability_count ]).to eq([ 1, 1, 1 ])
    end

    it "narrows kind counts to the active project filter" do
      create(:issue, :needs_input, project: project_a, body: questions_body)
      create(:issue, :needs_input, project: project_b, body: questions_body)
      create(:issue, project: project_b, paid_state: "manual_review", manual_review_reason: "Round limit reached.")

      availability = described_class.call(user: user, project: project_a)

      expect(availability.kind_counts[Inbox::Queue::CLARIFYING_QUESTIONS_KIND]).to eq(1)
      expect(availability.available_kinds).to contain_exactly(Inbox::Queue::CLARIFYING_QUESTIONS_KIND)
    end

    it "excludes questionless needs-input issues that the queue cannot render" do
      create(:issue, :needs_input, project: project_a, body: "Needs manual retry")

      availability = described_class.call(user: user)

      expect(availability.kind_counts[Inbox::Queue::CLARIFYING_QUESTIONS_KIND]).to eq(0)
      expect(availability.available_kinds).not_to include(Inbox::Queue::CLARIFYING_QUESTIONS_KIND)
      expect(availability.available_projects).not_to include(project_a)
      expect(availability.total_count).to eq(0)
    end

    # @spec OPERATOR-INBOX-002E @spec CHANGE-INTENT-INBOX-001
    it "counts retry-limited issues and pending change-intent drafts" do
      create(:issue, project: project_a, runner_retry_abandoned_at: 1.hour.ago, runner_retry_abandon_reason: "capped")
      create(:change_intent, :draft, project: project_b)

      availability = described_class.call(user: user)

      expect(availability.kind_counts[Inbox::Queue::RETRY_LIMITED_KIND]).to eq(1)
      expect(availability.kind_counts[Inbox::Queue::CHANGE_INTENT_DRAFT_KIND]).to eq(1)
    end

    # @spec DESIGN-RECONCILIATION-001
    it "counts open traceability gaps" do
      create(:design_artifact_finding, project: project_a, account: account)

      availability = described_class.call(user: user)

      expect(availability.kind_counts[Inbox::Queue::TRACEABILITY_GAP_KIND]).to eq(1)
    end

    # @spec OPERATOR-INBOX-020 DESIGN-RECONCILIATION-001
    it "does not offer the traceability-gap filter for informational deferred-state findings" do
      create(:design_artifact_finding, project: project_a, account: account, state: "deferred", status: "open")

      availability = described_class.call(user: user)

      expect(availability.kind_counts[Inbox::Queue::TRACEABILITY_GAP_KIND]).to eq(0)
      expect(availability.available_kinds).not_to include(Inbox::Queue::TRACEABILITY_GAP_KIND)
      expect(availability.total_count).to eq(0)
    end

    # @spec OPERATOR-INBOX-020
    it "keeps unverifiable coverage failures available" do
      create(:design_artifact_finding, project: project_a, account: account, state: "unverifiable")

      availability = described_class.call(user: user)

      expect(availability.kind_counts[Inbox::Queue::TRACEABILITY_GAP_KIND]).to eq(1)
    end

    # @spec OPERATOR-INBOX-002A
    it "counts merge-approval candidates via the shared signal check" do
      create(
        :issue, :pull_request, project: project_a,
        auto_merge_evaluated_at: Time.current, awaiting_approval_since: 2.hours.ago,
        auto_merge_blockers: {
          "failed" => [ { "signal" => "owner_approved", "status" => "failed" } ],
          "not_evaluated" => []
        }
      )

      availability = described_class.call(user: user)

      expect(availability.kind_counts[Inbox::Queue::MERGE_APPROVAL_KIND]).to eq(1)
    end

    # @spec INBOX-FOUNDATION-011 OPERATOR-INBOX-002K
    it "includes clear manual-merge decisions but excludes PRs awaiting checks" do
      project_a.update!(auto_merge_mode: "off", auto_pick_enabled: false)
      create(
        :issue, :pull_request, project: project_a, github_number: 42,
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: { "failed" => [], "not_evaluated" => [] }
      )
      create(
        :issue, :pull_request, project: project_a, github_number: 43,
        auto_merge_evaluated_at: Time.current,
        auto_merge_blockers: {
          "failed" => [ { "signal" => "checks_green", "status" => "failed" } ],
          "not_evaluated" => []
        }
      )

      availability = described_class.call(user: user)

      expect(availability.kind_counts[Inbox::Queue::MERGE_APPROVAL_KIND]).to eq(1)
    end
  end

  describe "#project_counts and #available_projects" do
    it "counts entries per project and hides projects with nothing waiting" do
      create(:issue, :needs_input, project: project_a, body: questions_body)
      untouched_project = create(:project, account: account, created_by: user, active: true, owner: "acme", repo: "gamma")

      availability = described_class.call(user: user)

      expect(availability.project_counts[project_a.id]).to eq(1)
      expect(availability.available_projects).to contain_exactly(project_a)
      expect(availability.available_projects).not_to include(untouched_project)
    end

    it "narrows project counts to the active kind filter" do
      create(:issue, :needs_input, project: project_a, body: questions_body)
      create(:issue, project: project_b, paid_state: "manual_review", manual_review_reason: "Round limit reached.")

      availability = described_class.call(user: user, kind: Inbox::Queue::MANUAL_REVIEW_KIND)

      expect(availability.available_projects).to contain_exactly(project_b)
      expect(availability.project_counts[project_b.id]).to eq(1)
    end

    # @spec AUTO-PICK-QUEUE-015 INBOX-FOUNDATION-010
    it "attributes one cross-project dependency cycle to every participating project" do
      first = create(:issue, project: project_a, github_state: "open")
      second = create(:issue, project: project_b, github_state: "open")
      create(:issue_dependency, issue: first, depends_on_issue: second)
      create_legacy_issue_dependency(issue: second, depends_on_issue: first)

      availability = described_class.call(user: user, kind: Inbox::Queue::DEPENDENCY_CYCLE_KIND)

      expect(availability.available_projects).to contain_exactly(project_a, project_b)
      expect(availability.total_count).to eq(1)
      expect(Inbox::Count.call(user:)).to eq(1)
      expect(availability.kind_counts[Inbox::Queue::DEPENDENCY_CYCLE_KIND]).to eq(1)
      both_projects = described_class.call(user:, projects: [ project_a, project_b ])
      expect(both_projects.kind_counts[Inbox::Queue::DEPENDENCY_CYCLE_KIND]).to eq(1)
      expect(availability.project_counts.slice(project_a.id, project_b.id)).to eq(project_a.id => 1, project_b.id => 1)
      expect(described_class.call(user: user, project: project_b).available_kinds)
        .to include(Inbox::Queue::DEPENDENCY_CYCLE_KIND)
    end

    # @spec AUTO-PICK-QUEUE-015 INBOX-FOUNDATION-010
    it "attributes supplied cross-project cycle entries without duplicating the occurrence" do
      first = create(:issue, project: project_a, github_state: "open")
      second = create(:issue, project: project_b, github_state: "open")
      create(:issue_dependency, issue: first, depends_on_issue: second)
      create_legacy_issue_dependency(issue: second, depends_on_issue: first)
      entries = Inbox::Queue.call(user: user, kind: Inbox::Queue::DEPENDENCY_CYCLE_KIND)

      availability = described_class.call(user: user, entries: entries)

      expect(entries.one?).to be(true)
      expect(availability.available_projects).to contain_exactly(project_a, project_b)
      expect(availability.project_counts.slice(project_a.id, project_b.id)).to eq(project_a.id => 1, project_b.id => 1)
    end
  end

  describe "#total_count" do
    it "ignores the active filters and matches Inbox::Count's unfiltered badge" do
      create(:issue, :needs_input, project: project_a, body: questions_body)
      create(:issue, project: project_b, paid_state: "manual_review", manual_review_reason: "Round limit reached.")

      availability = described_class.call(user: user, kind: Inbox::Queue::MANUAL_REVIEW_KIND, project: project_b)

      expect(availability.total_count).to eq(2)
      expect(availability.total_count).to eq(Inbox::Count.call(user: user))
    end
  end

  describe "#project_ids_for and #kinds_for" do
    it "exposes the full kind<->project matrix independent of the active filters" do
      create(:issue, :needs_input, project: project_a, body: questions_body)
      create(:issue, project: project_b, paid_state: "manual_review", manual_review_reason: "Round limit reached.")

      availability = described_class.call(user: user, kind: Inbox::Queue::MANUAL_REVIEW_KIND)

      expect(availability.project_ids_for(Inbox::Queue::CLARIFYING_QUESTIONS_KIND)).to contain_exactly(project_a.id)
      expect(availability.kinds_for(project_b)).to contain_exactly(Inbox::Queue::MANUAL_REVIEW_KIND)
    end
  end

  # @spec INBOX-FOUNDATION-006
  it "excludes projects the operator cannot see" do
    other_user = create(:user, account: create(:account))
    hidden_project = create(:project, account: other_user.account, created_by: other_user, active: true, owner: "acme", repo: "hidden")
    create(:issue, :needs_input, project: hidden_project, body: questions_body)

    availability = described_class.call(user: user)

    expect(availability.total_count).to eq(0)
  end

  # Every /inbox render reads the matrix (available_projects is built in
  # load_inbox), so like the Inbox::Count badge it must be cached behind the
  # dashboard cache version instead of re-running all twelve lanes per
  # request.
  describe "matrix caching" do
    around do |example|
      original_store = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
      example.run
    ensure
      Rails.cache = original_store
    end

    # @spec INBOX-FOUNDATION-010
    it "caches the per-user matrix for the TTL so repeated renders skip the lane work" do
      issue = create(:issue, :needs_input, project: project_a, body: questions_body)
      # Capture the counts eagerly — the Availability readers are lazy, so
      # deferring them to assertion time would re-read the (now mutated)
      # cache instead of the value the first call produced.
      first = described_class.call(user: user).kind_counts[Inbox::Queue::CLARIFYING_QUESTIONS_KIND]

      # update_column bypasses the model callbacks that bump the inbox cache
      # version, isolating the TTL behavior (the same trick Count's spec
      # uses).
      issue.update_column(:github_state, "closed")
      cached = described_class.call(user: user).kind_counts[Inbox::Queue::CLARIFYING_QUESTIONS_KIND]

      expect(first).to eq(1)
      expect(cached).to eq(1)
    end

    # @spec INBOX-PHASE-RELEVANCE-005
    it "caches the governed matrix so repeated filtered renders skip queue construction" do
      FeatureFlags.enable!(:automation_phases, project: project_a)
      create(:issue, :needs_input, project: project_a, body: questions_body)

      expect(Inbox::Queue).to receive(:call)
        .with(user: user, scope: Inbox::Queue::ACTIONABLE_SCOPE).once.and_call_original

      2.times { described_class.call(user: user, project: project_a).kind_counts }
    end

    # @spec INBOX-FOUNDATION-010 @spec INBOX-PHASE-RELEVANCE-005
    it "caches each Inbox scope in a distinct matrix" do
      create(:issue, :needs_input, project: project_a, body: questions_body)
      entry = Inbox::Queue.call(user: user).sole
      Inbox::Removals::Remove.call(entry:, user: user)

      actionable = described_class.call(user: user).total_count
      removed = described_class.call(user: user, scope: Inbox::Queue::REMOVED_SCOPE).total_count

      expect(actionable).to eq(0)
      expect(removed).to eq(1)
    end

    # @spec INBOX-FOUNDATION-010
    it "refreshes the matrix after the inbox cache version bumps" do
      issue = create(:issue, :needs_input, project: project_a, body: questions_body)
      described_class.call(user: user).kind_counts[Inbox::Queue::CLARIFYING_QUESTIONS_KIND]

      issue.update_column(:github_state, "closed")
      Dashboard::CacheVersion.bump(account, scope: Dashboard::CacheVersion::INBOX_SCOPE)
      refreshed = described_class.call(user: user)

      expect(refreshed.kind_counts[Inbox::Queue::CLARIFYING_QUESTIONS_KIND]).to eq(0)
      expect(refreshed.total_count).to eq(0)
    end

    # @spec INBOX-FOUNDATION-006
    it "keeps each operator's matrix in a separate cache entry" do
      create(:issue, :needs_input, project: project_a, body: questions_body)
      described_class.call(user: user)

      other_user = create(:user, account: account)

      expect(described_class.call(user: other_user).total_count).to eq(0)
    end
  end

  describe "project setup pending Inbox availability" do
    around do |example|
      original_store = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
      example.run
    ensure
      Rails.cache = original_store
    end

    # @spec PROJECT-READINESS-005
    it "uses the same project-backed readiness lane as the queue and count" do
      account = create(:account)
      user = create(:user, account: account)
      project = create(:project, account:, created_by: user, auto_pick_enabled: false, tdd_mode: "strict",
        readiness_gaps: [ { "description" => "CI is required." } ])

      availability = described_class.call(user: user)

      expect(availability.kind_counts[Inbox::Queue::PROJECT_SETUP_PENDING_KIND]).to eq(1)
      expect(availability.project_counts[project.id]).to eq(1)
    end

    # @spec PROJECT-READINESS-005 @spec PROJECT-READINESS-011
    it "includes verification-only projects with persisted setup gaps" do
      account = create(:account)
      user = create(:user, account: account)
      project = create(:project, account:, created_by: user, tdd_mode: "off",
        screenshot_settings: { "verification_enabled" => true },
        readiness_gaps: [ { "description" => "Start the application." } ])

      availability = described_class.call(user: user)

      expect(availability.kind_counts[Inbox::Queue::PROJECT_SETUP_PENDING_KIND]).to eq(1)
      expect(availability.project_counts[project.id]).to eq(1)
    end
  end
end
