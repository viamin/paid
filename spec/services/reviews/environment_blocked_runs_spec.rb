# frozen_string_literal: true

require "rails_helper"

RSpec.describe Reviews::EnvironmentBlockedRuns do
  let(:project) { create(:project) }
  let(:receipt) do
    { "automatic_review_dependencies" => {
      "version" => 1, "status" => "unavailable", "reason" => "compatible_image_unavailable"
    } }
  end

  def review(**attributes)
    create(:agent_run, :failed, project: project, goal: "review", trigger_type: "automatic",
      source_pull_request_number: 42, external_metadata: receipt, **attributes)
  end

  # @spec REVIEW-RESULT-005
  it "excludes pre-start stops from automatic review budgets in Ruby and SQL" do
    diagnostics = { "agent_result_category" => "infrastructure_pre_start" }
    blocked = review(external_metadata: {}, review_execution_diagnostics: diagnostics)
    provider_failure = review(external_metadata: {}, review_execution_diagnostics: { "agent_result_category" => "failed" })

    expect(described_class.blocked?(blocked)).to be(true)
    expect(described_class.blocked?(provider_failure)).to be(false)
    expect(described_class.exclude(project.agent_runs)).to contain_exactly(provider_failure)
  end

  # @spec CONTAINER-RUNTIME-084
  it "excludes only the same versioned automatic review failures in Ruby and SQL" do
    blocked = review
    counted = [
      review(trigger_type: "manual"),
      review(external_metadata: receipt.deep_merge("automatic_review_dependencies" => { "version" => 2 })),
      review(external_metadata: receipt.deep_merge("automatic_review_dependencies" => { "status" => "selected" })),
      review(external_metadata: receipt.deep_merge("automatic_review_dependencies" => { "status" => "fallback" })),
      review(external_metadata: receipt.deep_merge("automatic_review_dependencies" => { "reason" => "image_validation_failed" })),
      review(external_metadata: {}),
      review(goal: "create_pr")
    ]

    expect(described_class.blocked?(blocked)).to be(true)
    expect(counted.map { |run| described_class.blocked?(run) }).to all(be(false))
    expect(described_class.exclude(project.agent_runs).pluck(:id)).to match_array(counted.map(&:id))
  end
end
