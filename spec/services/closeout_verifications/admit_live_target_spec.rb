# frozen_string_literal: true

require "rails_helper"

RSpec.describe CloseoutVerifications::AdmitLiveTarget do
  let(:project) { create(:project) }
  let(:maintainer) { create(:user, :owner, account: project.account) }
  let(:issue) { create(:issue, project:) }
  let(:target_revision) { "development:fixture:content" }

  before do
    project.update!(created_by: maintainer)
    FeatureFlags.enable!(:automation_phases, project:)
    project.update!(automation_phase_settings: { "phases" => { "operations" => true } })
    StagedCloseoutAdoption::Enroll.call(project:, actor: maintainer, enabled: true)
    persist_assessment!
  end

  def persist_assessment!
    create(:agent_run, :completed, project:, issue:, reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "criteria" => [ { "criterion" => "Live evidence", "state" => "unmet" } ], "gaps" => []
    } })
  end

  def mapping(retry_policy: {})
    StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue:, attributes: {
      criterion_key: "Live evidence", stage: "live_environment", phase: "operations", target_shape: "live_signal",
      execution_path: "trusted_measurement", target_key: "agent_planning_hold_reconciliation_closed_count",
      environment_class: Rails.env.to_s, freshness_seconds: 60, retry_policy:
    })
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-012
  it "admits one signal-bound run and converges duplicate signal delivery" do
    reviewed = mapping
    first = described_class.call(project:, target_revision:)
    second = described_class.call(project:, target_revision:)

    expect(first.runs).to contain_exactly(an_object_having_attributes(closeout_mapping_id: reviewed.id,
      closeout_environment: Rails.env.to_s, closeout_target_revision: target_revision))
    expect(second.runs).to be_empty
    expect(AgentRun.where(goal: "closeout_verification").count).to eq(1)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-012
  it "keeps a changed environment target as a distinct run and refuses an absent signal" do
    mapping
    described_class.call(project:, target_revision:)
    changed = described_class.call(project:, target_revision: "development:fixture:changed")
    missing = described_class.call(project:, target_revision: nil)

    expect(changed).to be_admitted
    expect(missing.reason).to eq("live_target_unconfirmed")
    expect(AgentRun.where(goal: "closeout_verification").count).to eq(2)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "continues the identity generation while resetting mapping-scoped failure allowance after re-approval" do
    retry_policy = { "max_attempts" => 1, "max_renewals" => 0,
                     "retryable_outcomes" => [ "unavailable" ] }
    first_mapping = mapping(retry_policy:)
    first = described_class.call(project:, target_revision:).runs.sole
    first.update!(status: "failed", completed_at: Time.current,
      verification_result: { "closeout_verification" => { "outcome" => "unavailable" } })
    persist_assessment!
    replacement = mapping(retry_policy:)

    admitted = described_class.call(project:, target_revision:).runs.sole

    expect(first_mapping.reload.status).to eq("superseded")
    expect(admitted).to have_attributes(closeout_mapping_id: replacement.id,
      closeout_verification_generation: 1)
    expect(first.reload.closeout_verification_generation).to eq(0)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-021
  it "amends a one-shot live allowance counting only failures on the current target revision" do
    previous = ENV["PAID_DEPLOYED_REVISION"]
    ENV["PAID_DEPLOYED_REVISION"] = target_revision
    reviewed = mapping
    [ "development:fixture:superseded", target_revision ].each do |revision|
      described_class.call(project:, target_revision: revision).runs.sole.update!(status: "failed",
        completed_at: 2.minutes.ago, verification_result: { "closeout_verification" => { "outcome" => "setup_failed",
          "technical_evidence" => { "cleanup" => { "completed" => true } } } })
    end
    persist_assessment!

    result = StagedCloseoutAdoption::PolicyAmendments.amend(mapping: reviewed, project:, actor: maintainer,
      retry_policy: CloseoutVerifications::RetryPolicy.default_policy)

    expect(result.preview.summary).to include(eligible: true, remaining_attempts: 1)
    expect(described_class.call(project:, target_revision:).runs.sole)
      .to have_attributes(closeout_mapping_id: reviewed.id, closeout_verification_generation: 1)
  ensure
    ENV["PAID_DEPLOYED_REVISION"] = previous
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-012
  it "does not admit another tenant's mapping" do
    mapping
    other = create(:project)

    expect(described_class.call(project: other, target_revision:).runs).to be_empty
    expect(AgentRun.where(project: other, goal: "closeout_verification")).to be_empty
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-015
  it "returns no run when a concurrent admission wins the unique identity" do
    mapping
    allow(AgentRun).to receive(:create!).and_raise(ActiveRecord::RecordNotUnique,
      "duplicate key violates unique constraint #{described_class::IDENTITY_INDEX}")

    outcome = described_class.call(project:, target_revision:)

    expect(outcome.runs).to be_empty
    expect(outcome.reason).to eq("already_admitted")
  end
end
