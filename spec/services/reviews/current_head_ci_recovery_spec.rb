# frozen_string_literal: true

require "rails_helper"

RSpec.describe Reviews::CurrentHeadCiRecovery do
  let(:head_sha) { "a" * 40 }

  # @spec CONTAINER-RUNTIME-081
  it "binds usable CI to the current head and exact successful attempts" do
    context = described_class.context(checks: [ successful_check ], head_sha:)

    expect(context).to include("head_sha" => head_sha)
    expect(context.fetch("fingerprint")).to match(/\A[0-9a-f]{64}\z/)
    expect(context.fetch("attempts")).to eq([ { "kind" => "check_run", "id" => 123 } ])
  end

  # @spec CONTAINER-RUNTIME-081
  it "rejects incomplete, failed, stale, and identity-less CI" do
    expect(described_class.context(checks: [ successful_check.merge(status: "in_progress") ], head_sha:)).to be_nil
    expect(described_class.context(checks: [ successful_check.merge(conclusion: "failure") ], head_sha:)).to be_nil
    expect(described_class.context(checks: [ successful_check.merge(head_sha: "b" * 40) ], head_sha:)).to be_nil
    expect(described_class.context(checks: [ successful_check.except(:id) ], head_sha:)).to be_nil
  end

  # @spec CONTAINER-RUNTIME-081
  it "validates canonical check and workflow attempts without changing their fingerprint" do
    context = described_class.context(checks: [ successful_check,
      successful_check.merge(workflow_run: true, workflow_run_id: 456) ], head_sha:)

    expect(described_class.valid_context?(context:, head_sha:)).to be(true)
    expect(described_class.valid_context?(context:, head_sha: "b" * 40)).to be(false)
    expect(described_class.valid_context?(context: context.merge("fingerprint" => "0" * 64), head_sha:)).to be(false)
    expect(described_class.valid_context?(context: context.merge("attempts" => context["attempts"].reverse), head_sha:)).to be(false)
  end

  # @spec CONTAINER-RUNTIME-081
  it "durably recognizes a context already admitted for the same PR" do
    project = create(:project)
    context = described_class.context(checks: [ successful_check ], head_sha:)
    create(:agent_run, project:, goal: "review", trigger_type: "automatic", source_pull_request_number: 42,
      external_metadata: { described_class::METADATA_KEY => context })

    expect(described_class.claimed?(project:, pr_number: 42, context:)).to be(true)
    expect(described_class.claimed?(project:, pr_number: 43, context:)).to be(false)
  end

  def successful_check
    { id: 123, head_sha:, status: "completed", conclusion: "success" }
  end
end
