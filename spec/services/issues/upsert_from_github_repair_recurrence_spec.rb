# frozen_string_literal: true

require "rails_helper"

RSpec.describe Issues::UpsertFromGithub do
  let(:project) { create(:project, owner: "viamin", repo: "paid", allowed_github_usernames: [ "viamin" ]) }
  let(:client) { instance_double(GithubClient) }
  let(:now) { Time.utc(2026, 12, 12, 1) }
  let(:remote) do
    Struct.new(:id, :number, :title, :body, :state, :user, :labels, :pull_request,
      :created_at, :updated_at, :html_url).new(71, 7, "Repair query plan",
      "Keep this repair.\n\n<!-- pghero-overview-repair: query-plan -->", "open",
      Struct.new(:login).new("viamin"), [], nil, now, now, "https://github.com/viamin/paid/issues/7")
  end
  let(:issue) do
    create(:issue, project:, github_issue_id: remote.id, github_number: remote.number,
      title: remote.title, body: remote.body, github_creator_login: "viamin",
      github_state: "open", github_updated_at: now, paid_state: "manual_review",
      manual_review_reason: Issue::REOPEN_REVIEW_REQUIRED_REASON)
  end
  let(:repair) do
    PgHeroOverviewRepair.create!(project:, database: "primary", repair_key: "query-plan",
      title: remote.title, instructions: "Measure the query plan", rationale: "Repeated slow access",
      managed_issue: true, github_issue_number: remote.number)
  end
  let(:finding) do
    PgHeroOverviewFinding.create!(project:, repair:, database: "primary",
      finding_key: "suggested_index/issues/project_id", finding_type: "suggested_index",
      github_issue_number: remote.number, first_seen_at: now, last_seen_at: now,
      consecutive_observations: 3, observation: {})
  end
  let(:filer) { Development::PgHeroOverview::IssueFiler.new(project:, client:, now: -> { now }) }
  let(:approval_result) do
    Issues::ResolveReopenReview.call(issue:, actor: project.created_by,
      reason: "The same repair is still required.", revision: issue.github_updated_at.iso8601)
  end

  before do
    issue
    finding
    project.created_by.add_role(:member, project.account)
    allow(client).to receive(:all_issues) { [ remote ] }
    allow(client).to receive(:update_issue) do |_, _, **attributes|
      attributes.each { |key, value| remote.public_send("#{key}=", value) }
      remote.updated_at += 1.second
      remote.dup
    end
    allow(client).to receive(:add_comment) { remote.updated_at += 1.second }
    filer.resume
    synchronize
    approval_result
  end

  def synchronize
    described_class.call(project:, github_issue: remote)
    issue.reload
  end

  def close_recovered_repair
    expect(ProjectPolicy.new(project.created_by, project).run_agent?).to be(true)
    expect(approval_result).to be_success
    finding.update!(resolved_at: now)
    filer.resume
    expect(remote.state).to eq("closed")
    synchronize
  end

  def recur
    finding.update!(resolved_at: nil, last_seen_at: now)
    filer.resume
    expect(remote.state).to eq("open")
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "retains the approved intent through a scanner close/reopen without creating work" do
    close_recovered_repair
    original_decision = AccountActivityEvent.where(subject: issue, actor: project.created_by).last
    before_runs = AgentRun.count

    recur
    synchronize

    expect(issue.paid_state).to eq("new")
    expect(AgentRun.count).to eq(before_runs)
    expect(original_decision.reload.metadata).to include("reopen_review" => "resume_work")
    expect(AccountActivityEvent.where(subject: issue).last.metadata).to include(
      "reopen_review" => "retain_intent", "decision_event_id" => original_decision.id)
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "retains intent when GitHub returns its revision as an ISO-8601 string" do
    close_recovered_repair
    allow(client).to receive(:update_issue) do |_, _, **attributes|
      attributes.each { |key, value| remote.public_send("#{key}=", value) }
      remote.updated_at += 1.second
      remote.dup.tap { |response| response.updated_at = remote.updated_at.iso8601 }
    end

    recur
    synchronize

    expect(issue.paid_state).to eq("new")
    expect(AccountActivityEvent.where(subject: issue).last.metadata).to include(
      "reopen_review" => "retain_intent", "revision" => remote.updated_at.iso8601)
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "does not reuse consumed scanner evidence for a later external reopening" do
    close_recovered_repair
    recur
    synchronize
    expect(issue.paid_state).to eq("new")

    remote.state = "closed"
    synchronize
    remote.state = "open"
    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "keeps a manual reopening in review without scanner publication evidence" do
    close_recovered_repair
    remote.state = "open"
    remote.updated_at += 1.second

    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "keeps changed authored scope in review" do
    close_recovered_repair
    remote.body.prepend("Also replace the database engine.\n")

    recur
    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "keeps changed repair instructions in review" do
    close_recovered_repair
    repair.update!(instructions: "Replace the database engine")

    recur
    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "rejects body edits after the successful scanner publication" do
    close_recovered_repair
    recur
    remote.body += "\nDifferent owner requirements."

    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "rejects a later GitHub revision even if the body stayed identical" do
    close_recovered_repair
    recur
    remote.updated_at += 1.second

    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "reconciles a webhook observed before the scanner records its response" do
    close_recovered_repair
    allow(client).to receive(:update_issue) do |_, _, **attributes|
      attributes.each { |key, value| remote.public_send("#{key}=", value) }
      remote.updated_at += 1.second
      synchronize if attributes[:state] == "open"
      remote.dup
    end

    recur
    expect(issue.reload).to be_reopen_review_pending
    synchronize

    expect(issue.paid_state).to eq("new")
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "does not clear review while unfinished work exists" do
    close_recovered_repair
    recur
    create(:agent_run, project:, issue:, status: "queued")

    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "preserves an unrelated manual-review reason" do
    close_recovered_repair
    recur
    issue.update!(paid_state: "manual_review", manual_review_reason: "Owner must approve database access.")

    synchronize

    expect(issue).to have_attributes(paid_state: "manual_review", manual_review_reason: "Owner must approve database access.")
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "keeps expanded repair membership in review" do
    close_recovered_repair
    PgHeroOverviewFinding.create!(project:, repair:, database: "primary", finding_key: "new-query",
      finding_type: "suggested_index", github_issue_number: remote.number,
      first_seen_at: now, last_seen_at: now, resolved_at: now)

    recur
    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "keeps a new acceptance requirement in review" do
    close_recovered_repair
    repair.record_pending_acceptance!(requirement: "Owner must approve the new plan", source: "comment 456")

    recur
    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "does not infer scope from an authenticated legacy decision" do
    AccountActivityEvent.create!(account: project.account, actor: project.created_by,
      subject: issue, action: "issue.updated", metadata: {
        "reopen_review" => "resume_work", "reason" => "Historical approval", "revision" => issue.github_updated_at.iso8601
      })
    close_recovered_repair

    recur
    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "does not retain the decision for an issue whose author is no longer trusted" do
    close_recovered_repair
    recur
    remote.user.login = "unknown-contributor"

    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "permanently rejects a publication observed behind a newer synchronized revision" do
    close_recovered_repair
    recur
    issue.update!(github_updated_at: remote.updated_at + 1.second)

    synchronize
    expect(issue).to be_reopen_review_pending
    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "retains remote publication proof when the local scanner checkpoint fails" do
    close_recovered_repair
    finding.update!(resolved_at: nil, last_seen_at: now)
    repair_id = repair.id
    callback = lambda do |row|
      if row.id == repair_id && row.will_save_change_to_scanner_closed_at? && row.scanner_closed_at.nil?
        raise ActiveRecord::RecordInvalid, row
      end
    end
    PgHeroOverviewRepair.set_callback(:update, :before, callback)

    expect { filer.resume }.to raise_error(ActiveRecord::RecordInvalid)
    expect(remote.state).to eq("open")
    synchronize

    expect(issue.paid_state).to eq("new")
  ensure
    PgHeroOverviewRepair.skip_callback(:update, :before, callback) if callback
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "reconciles recurrence when synchronization missed the intermediate closure" do
    expect(approval_result).to be_success
    finding.update!(resolved_at: now)
    filer.resume
    expect(remote.state).to eq("closed")
    issue.update!(paid_state: "completed")

    recur
    synchronize

    expect(issue.paid_state).to eq("new")
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "does not reuse the decision after its actor loses project authority" do
    close_recovered_repair
    recur
    project.created_by.remove_role(:member, project.account)

    synchronize

    expect(issue).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "compares GitHub and database revisions as the same instant across time zones" do
    close_recovered_repair

    Time.use_zone("America/Los_Angeles") do
      recur
      synchronize

      expect(issue.github_updated_at.utc_offset).to eq(-8.hours)
      expect(issue.paid_state).to eq("new")
    end
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "consumes scanner evidence even when the issue was already eligible and synchronization missed closure" do
    expect(approval_result).to be_success
    finding.update!(resolved_at: now)
    filer.resume
    expect(remote.state).to eq("closed")

    recur
    synchronize

    expect(AccountActivityEvent.where(subject: issue).last.metadata).to include("reopen_review" => "retain_intent")
    remote.state = "closed"
    synchronize
    remote.state = "open"
    synchronize

    expect(issue).to be_reopen_review_pending
  end
end
