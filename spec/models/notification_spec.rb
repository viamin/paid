# frozen_string_literal: true

require "rails_helper"

RSpec.describe Notification do
  describe "associations" do
    it { is_expected.to belong_to(:account) }
    it { is_expected.to belong_to(:user).optional }
    it { is_expected.to belong_to(:subject).optional }
  end

  describe "validations" do
    it { is_expected.to validate_presence_of(:source) }
    it { is_expected.to validate_presence_of(:title) }

    it "validates nav_section inclusion" do
      notification = build(:notification, nav_section: "projects")
      expect(notification).to be_valid

      notification.nav_section = nil
      expect(notification).to be_valid

      notification.nav_section = "invalid_section"
      expect(notification).not_to be_valid
    end

    it "rejects javascript: action_url" do
      notification = build(:notification, action_url: "javascript:alert(1)")
      expect(notification).not_to be_valid
      expect(notification.errors[:action_url]).to include("must be a path or HTTP(S) URL")
    end

    it "rejects protocol-relative action_url" do
      notification = build(:notification, action_url: "//evil.com/phish")
      expect(notification).not_to be_valid
      expect(notification.errors[:action_url]).to include("must be a path or HTTP(S) URL")
    end

    it "accepts path action_url" do
      expect(build(:notification, action_url: "/projects/1")).to be_valid
    end

    it "accepts root path action_url" do
      expect(build(:notification, action_url: "/")).to be_valid
    end

    it "accepts http action_url" do
      expect(build(:notification, action_url: "https://example.com")).to be_valid
    end

    it "accepts nil action_url" do
      expect(build(:notification, action_url: nil)).to be_valid
    end

    it "validates severity inclusion" do
      notification = build(:notification, severity: :info)
      expect(notification).to be_valid

      notification.severity = :warning
      expect(notification).to be_valid

      notification.severity = :error
      expect(notification).to be_valid
    end

    # @spec NOTIFICATION-SEVERITY-007
    it "requires blocking notifications to use error severity" do
      notification = build(:notification, blocking: true, severity: :warning)

      expect(notification).not_to be_valid
      expect(notification.errors[:blocking]).to include("requires error severity")
    end
  end

  describe "enums" do
    it { is_expected.to define_enum_for(:severity).with_values(info: 0, warning: 1, error: 2) }
  end

  describe "scopes" do
    let(:account) { create(:account) }

    describe ".unread" do
      it "returns notifications without read_at" do
        unread = create(:notification, account: account)
        create(:notification, :read, account: account)

        expect(described_class.unread).to contain_exactly(unread)
      end
    end

    describe ".undismissed" do
      it "returns notifications without dismissed_at" do
        active = create(:notification, account: account)
        create(:notification, :dismissed, account: account)

        expect(described_class.undismissed).to contain_exactly(active)
      end
    end

    describe ".unresolved" do
      it "returns notifications without resolved_at" do
        active = create(:notification, account: account)
        create(:notification, :resolved, account: account)

        expect(described_class.unresolved).to contain_exactly(active)
      end
    end

    describe ".active" do
      it "returns undismissed and unresolved notifications" do
        active = create(:notification, account: account)
        create(:notification, :dismissed, account: account)
        create(:notification, :resolved, account: account)

        expect(described_class.active).to contain_exactly(active)
      end
    end

    describe ".badging" do
      # @spec NOTIFICATION-SEVERITY-004
      it "returns only active, unread blocking notifications" do
        warning = create(:notification, :warning, account: account)
        error = create(:notification, :error, account: account, blocking: true)
        create(:notification, :error, account: account)

        expect(described_class.badging).to contain_exactly(error)
        expect(described_class.active).to include(warning)
      end

      # @spec NOTIFICATION-SEVERITY-004
      it "excludes info, read, dismissed, and resolved notifications" do
        create(:notification, :info, account: account)
        create(:notification, :error, :read, account: account, blocking: true)
        create(:notification, :error, :dismissed, account: account, blocking: true)
        create(:notification, :error, :resolved, account: account, blocking: true)

        expect(described_class.badging).to be_empty
      end
    end

    describe ".blocking" do
      # @spec NOTIFICATION-SEVERITY-007
      it "returns only blocking notifications" do
        blocking = create(:notification, :error, account: account, blocking: true)
        create(:notification, :error, account: account, blocking: false)

        expect(described_class.blocking).to contain_exactly(blocking)
      end
    end

    describe ".for_nav_section" do
      it "returns notifications for the given nav section" do
        projects = create(:notification, account: account, nav_section: "projects")
        create(:notification, account: account, nav_section: "agent_runs")

        expect(described_class.for_nav_section("projects")).to contain_exactly(projects)
      end
    end

    describe ".recent" do
      it "returns notifications ordered by created_at desc" do
        old = create(:notification, account: account, created_at: 1.day.ago)
        recent = create(:notification, account: account, created_at: 1.minute.ago)

        expect(described_class.recent).to eq([ recent, old ])
      end
    end
  end

  describe "#resolved_project" do
    let(:account) { create(:account) }
    let(:project) { create(:project, account: account) }

    it "returns the subject itself when the subject is a project" do
      notification = create(:notification, account: account, subject: project)

      expect(notification.resolved_project).to eq(project)
    end

    it "returns the subject's project when the subject responds to :project" do
      issue = create(:issue, project: project)
      notification = create(:notification, account: account, subject: issue)

      expect(notification.resolved_project).to eq(project)
    end

    it "returns nil when the subject does not resolve to a project" do
      notification = create(:notification, account: account, subject: account)

      expect(notification.resolved_project).to be_nil
    end

    it "returns nil when there is no subject" do
      notification = create(:notification, account: account, subject: nil)

      expect(notification.resolved_project).to be_nil
    end
  end

  describe "partial-closeout prerequisite release (#4119 review)" do
    let(:account) { create(:account) }
    let(:project) { create(:project, account: account, auto_pick_enabled: true) }
    let(:parent) { create(:issue, :in_progress, project: project, github_state: "open") }
    let(:continuation_run) { AgentRun.where(project: project, issue: parent, status: "queued").last }

    before do
      # Create an open gap owner and a dependency edge from the parent, then
      # transition the owner to closed so +Issue#enqueue_newly_unblocked_dependents+
      # fires (EAGER-QUEUE-004) and eagerly enqueues a continuation run on the
      # otherwise-eligible parent. That setup isolates the notification gate
      # under test from the dependency gate.
      owner = create(:issue, project: project, github_state: "open")
      create(:issue_dependency, issue: parent, depends_on_issue: owner)
      owner.update!(github_state: "closed", github_updated_at: Time.current)
    end

    it "does not release the subject issue when the operator dismisses a partial-closeout prerequisite notification" do # @spec PARTIAL-CLOSEOUT-033
      create(:notification, :error, account: account, subject: parent,
        source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true)

      expect(continuation_run).to be_present
      # Dismissal is a presentation action, not prerequisite reconciliation.
      expect(Automation::Strategies::AutoPick::DefaultCandidateSource
        .eligible_for_dequeue?(project, parent.id, excluding_run_id: continuation_run.id)).to be(false)

      described_class.where(account: account, subject: parent,
        source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE).first
        .update!(dismissed_at: Time.current)

      expect(Automation::Strategies::AutoPick::DefaultCandidateSource
        .eligible_for_dequeue?(project, parent.id, excluding_run_id: continuation_run.id)).to be(false)
    end

    it "does not release the subject issue through generic notification resolution" do # @spec PARTIAL-CLOSEOUT-033
      create(:notification, :error, account: account, subject: parent,
        source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true)

      expect(continuation_run).to be_present
      expect(Automation::Strategies::AutoPick::DefaultCandidateSource
        .eligible_for_dequeue?(project, parent.id, excluding_run_id: continuation_run.id)).to be(false)

      Notifications::Resolve.call(
        account: account,
        source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE,
        subject: parent
      )

      expect(Automation::Strategies::AutoPick::DefaultCandidateSource
        .eligible_for_dequeue?(project, parent.id, excluding_run_id: continuation_run.id)).to be(false)
    end

    it "re-enqueues an eligible child when attribution reconciliation releases its sole prerequisite" do # @spec PARTIAL-CLOSEOUT-041
      notification = create(:notification, :error, account: account, subject: parent,
        source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true)
      continuation_run.update!(status: "cancelled")

      expect {
        notification.update!(resolved_at: Time.current, metadata: notification.metadata.merge(
          "released_by" => "reconciled_attribution", "released_at" => Time.current.iso8601
        ))
      }.to change { AgentRun.where(project: project, issue: parent, status: "queued").count }.from(0).to(1)
    end

    it "ignores dismissals of unrelated notification sources" do # @spec NO-OUTPUT-ISSUE-007
      notification = create(:notification, :error, account: account, subject: parent,
        source: "some_other_source", blocking: true)

      notification.update!(dismissed_at: Time.current)

      expect(Automation::Strategies::AutoPick::DefaultCandidateSource
        .eligible_for_dequeue?(project, parent.id, excluding_run_id: continuation_run.id)).to be(true)
    end

    it "rejects unaudited owner release markers" do # @spec PARTIAL-CLOSEOUT-072
      notification = create(:notification, :error, account: account, subject: parent,
        source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true)

      expect {
        notification.update!(resolved_at: Time.current,
          metadata: { "released_by" => "owner_requirement_withdrawn" })
      }.to raise_error(ActiveRecord::RecordInvalid)
    end

    it "releases a withdrawn owner requirement without claiming acceptance" do # @spec PARTIAL-CLOSEOUT-072 FACET-CONFIDENCE-025
      project.effective_owner.add_role(:owner, project.account)
      notification = create(:notification, :error, account: account, subject: parent,
        source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
        metadata: { "prerequisites" => [ { "identity" => "reference", "criterion" => "Optional human reference judgments" } ] })
      continuation_run.update!(status: "cancelled")

      expect {
        PartialCloseouts::WithdrawRequirement.call(notification:, actor: project.effective_owner,
          prerequisite_identity: "reference", reason: "Human feedback is optional",
          expected_intent_revision: PartialCloseouts::Assessment.intent_revision_for(parent))
      }.to change { AgentRun.where(project: project, issue: parent, status: "queued").count }.from(0).to(1)

      queued_run = AgentRun.where(project: project, issue: parent, status: "queued").sole
      expect(Automation::Strategies::AutoPick::DefaultCandidateSource
        .eligible_for_dequeue?(project, parent.id, excluding_run_id: queued_run.id)).to be(true)
      expect(parent.reload.github_state).to eq("open")
      expect(notification.reload.metadata.fetch("withdrawn_prerequisites").sole.fetch("criterion"))
        .to eq("Optional human reference judgments")
    end

    it "keeps a withdrawal-marked prerequisite held until resolution" do # @spec PARTIAL-CLOSEOUT-072
      create(:notification, :error, account: account, subject: parent,
        source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true,
        metadata: { "released_by" => "owner_requirement_withdrawn" })

      expect(Automation::Strategies::AutoPick::DefaultCandidateSource
        .eligible_for_dequeue?(project, parent.id, excluding_run_id: continuation_run.id)).to be(false)
    end

    it "does not double-enqueue if the issue is closed before dismissal" do # @spec NO-OUTPUT-ISSUE-007
      create(:notification, :error, account: account, subject: parent,
        source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, blocking: true)
      expect(continuation_run).to be_present
      parent.update!(github_state: "closed", github_updated_at: Time.current)

      described_class.where(account: account, subject: parent,
        source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE).first
        .update!(dismissed_at: Time.current)

      expect(AgentRun.where(project: project, issue: parent, status: "queued")).to be_empty
    end
  end
end
