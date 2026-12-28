# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::SourceClosureRecovery do
  let(:operator) { create(:user) }
  let(:project) { create(:project, account: operator.account, created_by: operator, auto_pick_enabled: true) }
  let(:run) { create(:agent_run, project:, status: "running", branch_name: "paid/recovery", result_commit_sha: "a" * 40) }

  def park
    described_class.park!(agent_run: run.reload, category: "timeout", attempts: 3)
  end

  # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061
  it "defaults to five independent automatic and operator claims, preserving lineage" do
    park
    5.times do
      expect(described_class.claim!(agent_run: run.reload)).to be(true)
      park
    end
    expect(described_class.claim!(agent_run: run.reload)).to be(false)
    5.times do
      expect(described_class.claim!(agent_run: run.reload, operator:)).to be(true)
      park
    end
    expect(described_class.claim!(agent_run: run.reload, operator:)).to be(false)
    expect(run.reload.reconciliation.fetch("source_closure_recovery")).to include(
      "automatic_recovery_attempt" => 5, "operator_recovery_attempt" => 5, "recovery_attempt" => 10)
  end

  # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061
  it "uses current persisted limits after exhaustion without resetting consumed claims" do
    project.update!(source_closure_automatic_max_attempts: 1, source_closure_operator_max_attempts: 1)
    run.project
    park
    expect(described_class.claim!(agent_run: run.reload)).to be(true)
    park
    expect(described_class.claim!(agent_run: run.reload)).to be(false)
    Project.find(project.id).update!(source_closure_automatic_max_attempts: 2)
    expect(described_class.claim!(agent_run: run.reload)).to be(true)
    park
    expect(described_class.claim!(agent_run: run.reload, operator:)).to be(true)
    park
    expect(described_class.claim!(agent_run: run.reload, operator:)).to be(false)
    Project.find(project.id).update!(source_closure_operator_max_attempts: 2)
    expect(described_class.claim!(agent_run: run.reload, operator:)).to be(true)
    expect(run.reload.reconciliation.fetch("source_closure_recovery")).to include(
      "automatic_recovery_attempt" => 2, "operator_recovery_attempt" => 2, "recovery_attempt" => 4)
  end

  # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061
  it "retains an active claim when limits are lowered and blocks the next claim" do
    park
    expect(described_class.claim!(agent_run: run)).to be(true)
    claimed_at = run.reload.reconciliation.dig("source_closure_recovery", "claimed_at")
    project.update!(source_closure_automatic_max_attempts: 1)
    expect(run.reload.reconciliation.dig("source_closure_recovery", "claimed_at")).to eq(claimed_at)
    park
    expect(described_class.claim!(agent_run: run.reload)).to be(false)
    expect(run.reload.reconciliation.dig("source_closure_recovery", "automatic_recovery_attempt")).to eq(1)
  end

  # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061
  it "projects current limits and rejects invalid settings" do
    expect(project.effective_source_closure_automatic_max_attempts).to eq(5)
    expect(project.effective_source_closure_operator_max_attempts).to eq(5)
    park
    run.update!(reconciliation: { "source_closure_recovery" => {
      "automatic_recovery_attempt" => 3, "operator_recovery_attempt" => 1,
      "stop_reason" => "automatic_recovery_budget_exhausted"
    } })
    status = PartialCloseouts::SourceClosureRecoveryStatus.for(agent_run: run, actor: operator)
    expect(status).to have_attributes(automatic_remaining: 2, operator_remaining: 4)
    expect(status.guidance).to include("current recovery limit permits another assessment request")
    %i[source_closure_automatic_max_attempts source_closure_operator_max_attempts].each do |attribute|
      [ 0, -1, 1.5, "invalid" ].each do |value|
        project.assign_attributes(attribute => value)
        expect(project).not_to be_valid
        expect(project.errors[attribute]).to be_present
      end
      project.assign_attributes(attribute => nil)
    end
  end
end
