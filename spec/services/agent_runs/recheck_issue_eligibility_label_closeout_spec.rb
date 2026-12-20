# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgentRuns::RecheckIssueEligibility do # @spec AUTOMATION-ACTIVATION-004
  let(:project) { create(:project, auto_pick_enabled: true) }
  let(:issue) { create(:issue, project:) }

  def label_run(**attributes)
    create(:agent_run, :queued, project:, issue:, goal: "create_pr",
      trigger_type: "automatic", auto_pick: false, **attributes)
  end

  def merge_implementation
    create(:issue, :pull_request, project:, parent_issue: issue,
      github_state: "closed", pr_review_phase: "merged")
  end

  it "cancels a label-created source run after implementation merges" do
    run = label_run
    merge_implementation

    expect(described_class.call(run)).to be(true)
    expect(run.reload.status).to eq("cancelled")
  end

  it "cancels the unstarted claimed label run during the merge race" do
    run = label_run(temporal_workflow_id: AgentRun::CLAIMED_SENTINEL)
    merge_implementation

    expect(described_class.call(run, after_claim: true)).to be(true)
    expect(run.reload.status).to eq("cancelled")
  end

  it "does not repeat a no-code completion through a label run" do
    issue.update!(no_code_required_at: 1.hour.ago)
    run = label_run

    expect(described_class.call(run)).to be(true)
    expect(run.reload.status).to eq("cancelled")
  end

  it "rechecks no-code evidence recorded after the issue association was cached" do
    run = label_run
    expect(run.issue.no_code_required_at).to be_nil
    Issue.where(id: issue.id).update_all(no_code_required_at: 1.hour.ago)

    expect(described_class.call(run)).to be(true)
    expect(run.reload.status).to eq("cancelled")
  end

  it "checks automatic authorization even when the run inherited manual priority" do
    merge_implementation
    run = label_run(trigger_type: "manual", external_metadata: { "automatic_authorization" => true })

    expect(described_class.call(run)).to be(true)
    expect(run.reload.status).to eq("cancelled")
  end

  it "preserves an automatically authorized existing-PR repair with manual priority" do
    pr = merge_implementation
    run = label_run(trigger_type: "manual", source_pull_request_number: pr.github_number,
      external_metadata: { "automatic_authorization" => true })

    expect(described_class.call(run)).to be(false)
    expect(run.reload.status).to eq("queued")
  end

  it "preserves explicit manual authority" do
    merge_implementation
    run = label_run(trigger_type: "manual")

    expect(described_class.call(run)).to be(false)
    expect(run.reload.status).to eq("queued")
  end

  it "preserves repairs of an existing PR linked to the source issue" do
    pr = merge_implementation
    run = label_run(source_pull_request_number: pr.github_number)

    expect(described_class.call(run)).to be(false)
    expect(run.reload.status).to eq("queued")
  end

  it "retains label admission without terminal evidence" do
    run = label_run

    expect(described_class.call(run)).to be(false)
    expect(run.reload.status).to eq("queued")
  end

  it "does not dequeue implementation-preparation analysis for a merged source" do
    merge_implementation
    run = label_run(goal: "analyze_issue")

    expect(described_class.call(run)).to be(true)
    expect(run.reload.status).to eq("cancelled")
  end

  it "does not cancel an executing workflow owner after merge" do
    run = label_run
    run.update!(status: "running", started_at: Time.current, temporal_workflow_id: "owned-workflow")
    merge_implementation

    described_class.call(run)

    expect(run.reload).to have_attributes(status: "running", temporal_workflow_id: "owned-workflow")
  end
end
