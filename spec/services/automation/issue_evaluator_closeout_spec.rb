# frozen_string_literal: true

require "rails_helper"

RSpec.describe Automation::IssueEvaluator do # @spec AUTOMATION-ACTIVATION-004
  let(:project) { create(:project, auto_pick_enabled: true, label_mappings: { "build" => "paid-build" }) }
  let(:issue) { create(:issue, project:, paid_state: "analyzed", labels: [ "paid-build" ]) }

  def decisions = described_class.new(record: issue.reload).call.decisions.map(&:type)

  it "does not restart coding for an issue with a merged implementation" do
    create(:issue, :pull_request, project:, parent_issue: issue,
      github_state: "closed", pr_review_phase: "merged")

    expect(decisions).to eq([ "noop" ])
  end

  it "does not repeat an agent-declared no-code outcome" do
    issue.update!(no_code_required_at: 1.hour.ago)

    expect(decisions).to eq([ "noop" ])
  end

  it "checks a no-code outcome persisted after the evaluator loaded its issue" do
    evaluator = described_class.new(record: issue)
    Issue.where(id: issue.id).update_all(no_code_required_at: 1.hour.ago)

    expect(evaluator.call.decisions.map(&:type)).to eq([ "noop" ])
  end

  it "uses run-recorded merged evidence when the PR parent was not synchronized" do
    pr = create(:issue, :pull_request, project:, github_state: "closed", pr_review_phase: "merged")
    create(:agent_run, :completed, project:, issue:, goal: "create_pr",
      pull_request_number: pr.github_number, pull_request_url: pr.github_url)
    issue.update!(paid_state: "analyzed")

    expect(decisions).to eq([ "noop" ])
  end

  it "keeps the explicit label entry point for a source without terminal evidence" do
    expect(decisions).to eq([ "queue_create_pr_run" ])
  end

  it "does not treat another issue's merged PR as this issue's delivery" do
    create(:issue, :pull_request, project:, github_state: "closed", pr_review_phase: "merged")

    expect(decisions).to eq([ "queue_create_pr_run" ])
  end

  it "honors the shared eligibility exception for a current partial closeout" do
    pr = create(:issue, :pull_request, project:, parent_issue: issue,
      github_state: "closed", pr_review_phase: "merged")
    run = create(:agent_run, :completed, project:, issue:, goal: "create_pr",
      pull_request_number: pr.github_number, pull_request_url: pr.github_url, completed_at: 2.hours.ago)
    issue.update!(paid_state: "analyzed")
    assessment = PartialCloseouts::Assessment.snapshot(run,
      { "gaps" => [ { "criterion" => "Remaining implementation", "kind" => "agent" } ] })
    run.update!(reconciliation: { "status" => "reconciled", "assessment" => assessment })

    expect(decisions).to eq([ "queue_create_pr_run" ])
  end

  context "with auto-enhancement enabled" do
    let(:project) do
      create(:project, auto_pick_enabled: true, auto_enhance_enabled: true, label_integration_mode: "ignored")
    end
    let(:issue) { create(:issue, project:, paid_state: "analyzed", paid_activation_state: "activated") }

    it "does not start implementation-preparation analysis after a merge" do
      create(:issue, :pull_request, project:, parent_issue: issue,
        github_state: "closed", pr_review_phase: "merged")

      expect(decisions).to eq([ "noop" ])
    end

    it "preserves implementation-preparation analysis without terminal evidence" do
      expect(decisions).to eq([ "queue_analyze_issue_run" ])
    end
  end
end
