# frozen_string_literal: true

require "rails_helper"

RSpec.describe CloseoutVerifications::AdmitLiveTarget do
  let(:project) { create(:project) }
  let(:maintainer) { create(:user, :owner, account: project.account) }
  let(:issue) { create(:issue, project:) }
  let(:target_revision) { "development:fixture:content" }

  around do |example|
    previous = ENV["PAID_DEPLOYED_REVISION"]
    ENV["PAID_DEPLOYED_REVISION"] = target_revision
    example.run
  ensure
    ENV["PAID_DEPLOYED_REVISION"] = previous
  end

  before do
    project.update!(created_by: maintainer)
    FeatureFlags.enable!(:automation_phases, project:)
    project.update!(automation_phase_settings: { "phases" => { "operations" => true } })
    StagedCloseoutAdoption::Enroll.call(project:, actor: maintainer, enabled: true)
    create(:agent_run, :completed, project:, issue:, reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "criteria" => [ { "criterion" => "Live evidence", "state" => "unmet" } ], "gaps" => []
    } })
  end

  def mapping(**overrides)
    StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue:, attributes: {
      criterion_key: "Live evidence", stage: "live_environment", phase: "operations", target_shape: "live_signal",
      execution_path: "trusted_measurement", target_key: "agent_planning_hold_reconciliation_closed_count",
      environment_class: Rails.env.to_s, freshness_seconds: 60
    }.merge(overrides))
  end

  def exhaust_identity(first)
    0.upto(AgentRun::MAX_CLOSEOUT_VERIFICATION_GENERATION) do |generation|
      run = generation.zero? ? first : first.dup
      run.proxy_token = nil unless generation.zero?
      run.update!(status: "failed", completed_at: 2.minutes.ago,
        closeout_verification_generation: generation,
        verification_result: { "closeout_verification" => { "outcome" => "failed" } })
    end
  end

  def complete_generations(first, outcomes)
    outcomes.each_with_index do |outcome, generation|
      run = generation.zero? ? first : first.dup
      unless generation.zero?
        run.proxy_token = nil
        run.assign_attributes(status: "queued", completed_at: nil, verification_result: {},
          closeout_verification_generation: generation)
        run.save!
      end
      outcome == "observed" ? CloseoutVerificationJob.perform_now(run.id) : fail_run(run, outcome)
      travel 61.seconds
    end
  end

  def fail_run(run, outcome)
    run.update!(status: "failed", completed_at: Time.current,
      verification_result: { "closeout_verification" => { "outcome" => outcome } })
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

  # @spec STAGED-CLOSEOUT-ADOPTION-012 STAGED-CLOSEOUT-ADOPTION-020
  it "continues the identity generation beyond the old mapping's allowance after replacement" do
    original = mapping
    first = described_class.call(project:, target_revision:).runs.sole
    exhaust_identity(first)
    create(:agent_run, :completed, project:, issue:, reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "criteria" => [ { "criterion" => "Live evidence", "state" => "unmet" } ], "gaps" => []
    } })
    replacement = StagedCloseoutAdoption::Mappings.approve(project:, actor: maintainer, issue:, attributes: {
      criterion_key: "Live evidence", stage: "live_environment", phase: "operations", target_shape: "live_signal",
      execution_path: "trusted_measurement", target_key: "agent_planning_hold_reconciliation_closed_count",
      environment_class: Rails.env.to_s, freshness_seconds: 60,
      retry_policy: { "max_attempts" => 1, "max_renewals" => 1 }
    })

    renewed = described_class.call(project:, target_revision:).runs.sole

    expect(original.reload).not_to be_current
    expect(renewed).to have_attributes(closeout_mapping_id: replacement.id, closeout_verification_generation: 7)
  end

  # @spec STAGED-CLOSEOUT-ADOPTION-020
  it "admits the maximum combined failure and renewal generation" do
    reviewed = mapping(retry_policy: { "max_attempts" => 3, "max_renewals" => 3 })
    first = described_class.call(project:, target_revision:).runs.sole
    complete_generations(first, %w[failed observed failed observed failed observed])

    admission = described_class.call(project:, target_revision:)
    expect(admission.runs).not_to be_empty, admission.reason
    renewed = admission.runs.sole

    expect(renewed).to have_attributes(closeout_mapping_id: reviewed.id, closeout_verification_generation: 6)
  ensure
    travel_back
  end
end
