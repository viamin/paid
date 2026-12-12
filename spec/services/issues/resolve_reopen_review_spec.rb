# frozen_string_literal: true

require "rails_helper"

RSpec.describe Issues::ResolveReopenReview do
  let(:project) { create(:project) }
  let(:actor) { project.created_by }
  let(:issue) do
    create(:issue, project:, paid_state: "manual_review",
      manual_review_reason: Issue::REOPEN_REVIEW_REQUIRED_REASON,
      github_updated_at: Time.current.change(usec: 0))
  end

  # @spec ISSUE-REOPEN-REVIEW-005
  it "records an authorized current-revision decision without creating a run" do
    result = described_class.call(issue:, actor:, reason: "Closure evidence is incomplete.", revision: issue.github_updated_at.iso8601)

    expect(result).to be_success
    expect(issue.reload.paid_state).to eq("new")
    expect(AccountActivityEvent.last).to have_attributes(actor:, subject: issue, action: "issue.updated")
    expect(AccountActivityEvent.last.metadata).to include("reopen_review" => "resume_work", "revision" => issue.github_updated_at.iso8601)
  end

  # @spec ISSUE-REOPEN-REVIEW-005
  it "retains the hold for a stale revision or active work" do
    stale = described_class.call(issue:, actor:, reason: "Need more work.", revision: "stale")
    expect(stale.status).to eq(:stale)
    expect(issue.reload).to be_reopen_review_pending

    create(:agent_run, project:, issue:, status: "queued")
    active = described_class.call(issue:, actor:, reason: "Need more work.", revision: issue.github_updated_at.iso8601)
    expect(active.status).to eq(:active_work)
    expect(issue.reload).to be_reopen_review_pending
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "records comparable repair scope with the authenticated intent decision" do
    actor.add_role(:member, project.account)
    expect(ProjectPolicy.new(actor, project).run_agent?).to be(true)
    project.update!(allowed_github_usernames: [ "viamin" ])
    issue.update!(github_creator_login: "viamin", body: "Keep this repair.\n\n<!-- pghero-overview-repair: slow-primary -->")
    PgHeroOverviewRepair.create!(project:, database: "primary", repair_key: "slow-primary",
      title: issue.title, instructions: "Measure the query plan", rationale: "Repeated slow query",
      managed_issue: true, github_issue_number: issue.github_number)

    result = described_class.call(issue:, actor:, reason: "The same repair remains required.", revision: issue.github_updated_at.iso8601)

    expect(result).to be_success
    evidence = AccountActivityEvent.last.metadata.fetch("reopen_review_scope")
    expect(evidence).to include("version" => 1, "digest" => match(/\A[0-9a-f]{64}\z/))
    expect(AccountActivityEvent.last.actor).to eq(actor)
    expect { AccountActivityEvent.last.update!(metadata: {}) }.to raise_error(ActiveRecord::ReadOnlyRecord)
    expect(issue.agent_runs).to be_empty
  end

  # @spec ISSUE-REOPEN-REVIEW-006
  it "does not invent comparable repair scope for a generic issue" do
    actor.add_role(:member, project.account)
    described_class.call(issue:, actor:, reason: "Resume this issue.", revision: issue.github_updated_at.iso8601)

    expect(AccountActivityEvent.last.metadata).not_to have_key("reopen_review_scope")
  end
end
