# frozen_string_literal: true

require "rails_helper"

# @spec AUTO-MERGE-012
RSpec.describe PullRequests::TechnicalMergeBlockers do
  let(:account) { create(:account) }
  let(:actor) { create(:user, :owner, account:) }
  let(:project) { create(:project, account:, created_by: actor) }
  let(:issue) { create(:issue, :pull_request, project:) }
  let(:owner) { create(:issue, project:) }
  let(:head) { "a" * 40 }

  before do
    owner
    issue
  end

  def record(reason: "SDK reservation can time out", head_sha: head)
    described_class.record!(issue:, actor:, key: "safe_worker_adoption", head_sha:,
      reason:, owner_issue_id: owner.id, release_condition: "Pass the real finite-attempt SDK controls")
  end

  it "records technical work without a label or human approval request" do
    expect { record }.to change { account.account_activity_events.count }.by(1)
    expect(described_class.blocked?(issue.reload)).to be(true)
    expect(issue.labels).to be_empty
    expect(issue.hold_for_review).to be(false)
    expect(described_class.entries(issue).sole).to include("owner_issue_id" => owner.id,
      "head_sha" => head, "release_condition" => "Pass the real finite-attempt SDK controls")
  end

  it "keeps independent blockers when another entry is updated" do
    record
    described_class.record!(issue:, actor:, key: "ci", head_sha: head,
      reason: "Tests fail", owner_issue_id: owner.id, release_condition: "Pass current tests")
    record(reason: "New SDK failure")
    expect(described_class.entries(issue.reload).map { |b| b.fetch("key") }).to contain_exactly("ci", "safe_worker_adoption")
  end

  it "refuses to release a refreshed stop using an old entry version" do
    old = record
    record(reason: "A distinct current failure")
    expect {
      described_class.resolve!(issue:, actor:, key: old.fetch("key"), version: old.fetch("version"),
        head_sha: head, evidence: "Old result")
    }.to raise_error(ArgumentError, /changed/)
    expect(described_class.blocked?(issue.reload)).to be(true)
  end

  it "resolves only the selected entry with applicable evidence and retains a human hold" do
    entry = record
    issue.update!(labels: [ "paid-hold-review" ])
    provider = instance_double(Automation::Providers::Github::RepositoryProvider)
    allow(Automation::Providers::Resolver).to receive(:repository_for).with(project).and_return(provider)
    allow(provider).to receive(:fetch_pull_request).with(repo: project.full_name, number: issue.github_number)
      .and_return(Struct.new(:head_sha).new(head))
    described_class.resolve!(issue:, actor:, key: entry.fetch("key"), version: entry.fetch("version"),
      head_sha: head, evidence: "Current SDK controls passed; receipt 123")
    expect(described_class.blocked?(issue.reload)).to be(false)
    expect(issue.labels).to eq([ "paid-hold-review" ])
    expect(account.account_activity_events.last.metadata).to include("evidence" => "Current SDK controls passed; receipt 123")
  end

  it "rejects an owner outside this project" do
    foreign = create(:issue)
    expect {
      described_class.record!(issue:, actor:, key: "ci", head_sha: head, reason: "Tests fail",
        owner_issue_id: foreign.id, release_condition: "Pass tests")
    }.to raise_error(ActiveRecord::RecordNotFound)
  end

  it "retains the stop when resolution evidence names a stale provider head" do
    entry = record
    provider = instance_double(Automation::Providers::Github::RepositoryProvider)
    allow(Automation::Providers::Resolver).to receive(:repository_for).with(project).and_return(provider)
    allow(provider).to receive(:fetch_pull_request).and_return(Struct.new(:head_sha).new("b" * 40))
    expect {
      described_class.resolve!(issue:, actor:, key: entry.fetch("key"), version: entry.fetch("version"),
        head_sha: head, evidence: "Old head passed")
    }.to raise_error(ArgumentError, /head changed/)
    expect(described_class.blocked?(issue.reload)).to be(true)
  end

  it "retains a refreshed stop when an observed resolution uses its old version" do # @spec TDD-PR-010
    observed = record
    refreshed = record(reason: "A newly reproduced failure")

    expect {
      described_class.resolve_observed!(issue:, actor:, key: observed.fetch("key"), version: observed.fetch("version"),
        head_sha: head, evidence: "Earlier review was clean")
    }.to raise_error(ArgumentError, /changed/)

    expect(described_class.entries(issue.reload)).to include(refreshed)
  end

  it "resolves an observed stop recorded before the current reviewed head" do # @spec TDD-PR-010
    entry = record(head_sha: "a" * 40)

    described_class.resolve_observed!(issue:, actor:, key: entry.fetch("key"), version: entry.fetch("version"),
      head_sha: "b" * 40, evidence: "Current-head test-contract review was clean")

    expect(described_class.entries(issue.reload)).to be_empty
    expect(account.account_activity_events.last.metadata).to include("blocker" => entry, "head_sha" => "b" * 40)
  end

  it "refuses backend writes from a viewer" do
    viewer = create(:user, :viewer, account:)
    expect {
      described_class.record!(issue:, actor: viewer, key: "ci", head_sha: head, reason: "Test",
        owner_issue_id: owner.id, release_condition: "Pass")
    }.to raise_error(Pundit::NotAuthorizedError)
  end

  it "fails closed for malformed stored state" do
    issue.update_column(:technical_merge_blockers, { "unexpected" => "payload" })
    expect(described_class.blocked?(issue.reload)).to be(true)
    expect(described_class.entries(issue).sole.fetch("reason")).to include("unavailable")
  end

  it "rejects oversized reasons rather than storing unbounded input" do
    expect { record(reason: "x" * 501) }.to raise_error(ArgumentError, /reason/)
    expect(issue.reload.technical_merge_blockers).to eq([])
  end

  it "rolls back the stop if its audit record cannot be persisted" do
    allow(Audit::RecordEvent).to receive(:call).and_raise(ActiveRecord::RecordInvalid)
    expect { record }.to raise_error(ActiveRecord::RecordInvalid)
    expect(issue.reload.technical_merge_blockers).to be_empty
  end

  it "retains a stop refreshed while resolution is fetching the current head" do
    entry = record
    provider = instance_double(Automation::Providers::Github::RepositoryProvider)
    allow(Automation::Providers::Resolver).to receive(:repository_for).with(project).and_return(provider)
    allow(provider).to receive(:fetch_pull_request) do
      record(reason: "A newly reproduced failure")
      Struct.new(:head_sha).new(head)
    end
    expect {
      described_class.resolve!(issue:, actor:, key: entry.fetch("key"), version: entry.fetch("version"),
        head_sha: head, evidence: "Earlier controls passed")
    }.to raise_error(ArgumentError, /changed/)
    expect(described_class.entries(issue.reload).sole.fetch("reason")).to eq("A newly reproduced failure")
  end

  describe "technical acceptance follow-ups" do # @spec AUTO-MERGE-012
    let(:checks) { [ { id: 11, name: "CI", status: "completed", conclusion: "success" } ] }
    let(:evidence) { described_class.followup_evidence(issue:, head_sha: head, checks:) }

    before do
      record
      stub_request(:post, %r{\Ahttps://api\.github\.com/repos/#{Regexp.escape(project.full_name)}/issues/\d+/labels})
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })
    end

    def previous_attempt(snapshot, **attributes)
      create(:agent_run, project:, issue:, goal: "create_pr", source_pull_request_number: issue.github_number,
        status: "completed", started_at: 1.minute.ago,
        external_metadata: { "technical_merge_blocker_followup" => snapshot }, **attributes)
    end

    it "offers exact-version work on the current PR without activating its owner issue" do
      expect(evidence).to include("issue_id" => issue.id, "pull_request_number" => issue.github_number,
        "head_sha" => head, "entries" => described_class.entries(issue))
      expect(owner.reload.agent_runs).to be_empty
      expect(described_class.blocked?(issue.reload)).to be(true)
    end

    it "suppresses a repeated started attempt for the same evidence" do
      previous_attempt(evidence)
      expect(described_class.followup_evidence(issue:, head_sha: head, checks:)).to be_nil
    end

    it "suppresses a queued attempt for the same evidence" do
      create(:agent_run, :queued, project:, issue:, goal: "create_pr",
        source_pull_request_number: issue.github_number,
        external_metadata: { "technical_merge_blocker_followup" => evidence })

      expect(described_class.followup_evidence(issue:, head_sha: head, checks:)).to be_nil
    end

    it "reconsiders a new head through ordinary follow-up limits" do
      previous_attempt(evidence)
      expect(described_class.followup_evidence(issue:, head_sha: "b" * 40, checks:)).to be_present
    end

    it "reconsiders a materially changed check observation" do
      previous_attempt(evidence)
      expect(described_class.followup_evidence(issue:, head_sha: head, checks: [ checks.first.merge(id: 12) ])).to be_present
    end

    it "reconsiders a replacement blocker version" do
      previous_attempt(evidence)
      record(reason: "A newly verified failure")
      expect(described_class.followup_evidence(issue:, head_sha: head, checks:)).to be_present
    end

    it "does not permanently consume work cancelled before execution" do
      previous_attempt(evidence, status: "cancelled", started_at: nil)
      expect(described_class.followup_evidence(issue:, head_sha: head, checks:)).to be_present
    end

    it "does not interpret unavailable check data as empty successful evidence" do
      expect(described_class.followup_evidence(issue:, head_sha: head, checks: nil)).to be_nil
      expect(described_class.followup_evidence(issue:, head_sha: head, checks: [])).to be_nil
    end

    it "waits for pending checks" do
      checks.first.merge!(status: "in_progress", conclusion: nil)
      expect(evidence).to be_nil
    end

    it "respects a paused responsible issue" do
      owner.update!(paused: true)
      expect(evidence).to be_nil
    end

    it "refuses an invalid stored blocker" do
      issue.update_column(:technical_merge_blockers, [ { "key" => "broken" } ])
      expect(evidence).to be_nil
    end

    it "refuses an owner from another project" do
      entries = described_class.entries(issue)
      entries.first["owner_issue_id"] = create(:issue).id
      issue.update_column(:technical_merge_blockers, entries)
      expect(evidence).to be_nil
    end

    it "does not manufacture work from the derived main-CI stop" do
      issue.update!(technical_merge_blockers: [])
      allow(MainCi::MergeGate).to receive(:blocked?).with(issue).and_return(true)
      expect(evidence).to be_nil
      expect(described_class.blocked?(issue)).to be(true)
    end

    it "does not route a TDD review-capability stop into generic create-pr repair" do # @spec TDD-PR-010
      issue.update!(technical_merge_blockers: [])
      described_class.record!(issue:, actor:, key: "tdd_review_capability", head_sha: head,
        reason: "Test-contract review capability was unavailable.", owner_issue_id: owner.id,
        release_condition: "Verify a purpose-bound test-contract review on this PR head.")

      expect(described_class.followup_evidence(issue:, head_sha: head, checks:)).to be_nil
    end

    it "rejects stale head and entry versions before starting queued work" do
      snapshot = evidence
      expect(described_class.followup_current?(issue:, evidence: snapshot, head_sha: "b" * 40)).to be(false)
      record(reason: "Replacement stop")
      expect(described_class.followup_current?(issue:, evidence: snapshot, head_sha: head)).to be(false)
    end

    it "rejects removed blockers and newly paused owners" do
      snapshot = evidence
      owner.update!(paused: true)
      expect(described_class.followup_current?(issue:, evidence: snapshot, head_sha: head)).to be(false)
      issue.update!(technical_merge_blockers: [])
      expect(described_class.followup_current?(issue:, evidence: snapshot, head_sha: head)).to be(false)
    end

    it "does not transfer task evidence to another PR" do
      snapshot = evidence.merge("issue_id" => issue.id + 1)
      expect(described_class.followup_current?(issue:, evidence: snapshot, head_sha: head)).to be(false)
    end

    it "keeps acceptance actionable after its responsible issue closes" do
      owner.update!(github_state: "closed")
      expect(evidence).to be_present
      expect(described_class.blocked?(issue.reload)).to be(true)
    end

    it "normalizes check ordering rather than creating work for the same observation" do
      second = { id: 12, name: "Security", status: "completed", conclusion: "success" }
      snapshot = described_class.followup_evidence(issue:, head_sha: head, checks: checks + [ second ])
      previous_attempt(snapshot)
      expect(described_class.followup_evidence(issue:, head_sha: head, checks: [ second ] + checks)).to be_nil
    end
  end
end
