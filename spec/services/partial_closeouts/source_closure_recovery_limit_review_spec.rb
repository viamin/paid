# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::SourceClosureRecovery do
  let(:operator) { create(:user) }
  let(:project) { create(:project, account: operator.account, created_by: operator, auto_pick_enabled: true) }
  let(:run) { create(:agent_run, project:, status: "running", branch_name: "paid/recovery", result_commit_sha: "a" * 40) }

  def park
    described_class.park!(agent_run: run.reload, category: "timeout", attempts: 3)
  end

  # @spec PARTIAL-CLOSEOUT-061 PARTIAL-CLOSEOUT-072
  it "distinguishes a hard cost stop from available recovery claim allowance" do
    create(:cost_budget, :hard_stop, project:, current_usage_cents: 100_000)
    park
    expect(described_class.claim!(agent_run: run.reload)).to be(false)
    expect(run.reload.reconciliation.dig("source_closure_recovery", "stop_reason"))
      .to eq("automatic_recovery_cost_budget_exhausted")
    status = PartialCloseouts::SourceClosureRecoveryStatus.for(agent_run: run)
    expect(status).to have_attributes(automatic_attempts: 0, automatic_remaining: 5)
    expect(status.guidance).to include("cost budget exhausted")
    expect(status.guidance).not_to include("current recovery limit permits")
  end

  # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-072
  it "reports a limit reduction during status rendering without crashing or authorizing recovery" do
    park
    run.update!(reconciliation: { "source_closure_recovery" => {
      "operator_recovery_attempt" => 1, "stop_reason" => "operator_recovery_budget_exhausted"
    } })
    allow(described_class).to receive(:operator_admission).and_wrap_original do |original, **arguments|
      Project.find(project.id).update!(source_closure_operator_max_attempts: 1)
      original.call(**arguments)
    end

    status = PartialCloseouts::SourceClosureRecoveryStatus.for(agent_run: run, actor: operator)

    expect(status).to have_attributes(action: "none", admission_reason: "operator_recovery_budget_exhausted")
    expect(status.guidance).to include("operator recovery allowance is exhausted")
    expect(run.reload.reconciliation.dig("source_closure_recovery", "operator_recovery_attempt")).to eq(1)
  end

  # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061 PARTIAL-CLOSEOUT-072
  it "rejects a status projection using another project's allowance" do
    other_project = create(:project, account: operator.account, source_closure_operator_max_attempts: 99)
    expect {
      PartialCloseouts::SourceClosureRecoveryStatus.for(agent_run: run, project_snapshot: other_project)
    }.to raise_error(ArgumentError, "Recovery limits must belong to the run's project")
  end

  # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061 PARTIAL-CLOSEOUT-072
  it "retains branch mismatch guidance after the claim limit increases" do
    park
    run.update!(reconciliation: { "source_closure_recovery" => {
      "automatic_recovery_attempt" => 3, "stop_reason" => "automatic_recovery_budget_exhausted",
      "failure_category" => "branch_mismatch"
    } })

    status = PartialCloseouts::SourceClosureRecoveryStatus.for(agent_run: run, actor: operator)

    expect(status).to have_attributes(state: "branch_mismatch", automatic_remaining: 2)
    expect(status.guidance).to include("Branch and head no longer match")
  end
end
