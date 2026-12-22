# frozen_string_literal: true

require "rails_helper"

RSpec.describe Tdd::ClassifyTestReviewFeedback do
  let(:project) { create(:project) }
  let(:feedback) do
    {
      "reviews" => [ { "review_id" => 7, "author" => "paid-code-reviewer[bot]", "body" => "Implement it and fix the assertion." } ],
      "threads" => [ { "thread_id" => "T1", "comments" => [ {
        "author" => "paid-code-reviewer[bot]", "body" => "Production is missing.", "path" => "spec/widget_spec.rb", "line" => 12
      } ] } ]
    }
  end

  it "retains only contract-defect feedback with its source identity" do # @spec TDD-PR-008
    feedback.fetch("reviews").first["submitted_at"] = "2026-12-03T01:00:00Z"
    response = instance_double(AgentHarness::Response, success?: true, output: JSON.generate(
      outcome: "mixed", defects: [ { source_key: "review:7", body: "Fix the assertion." } ]
    ))
    expect(Llm::Request).to receive(:call).with(
      prompt: a_kind_of(String), project: project, timeout: eq(300).and(be_a(Integer))
    ).and_return(response)

    result = described_class.call(project:, feedback:)

    expect(result.outcome).to eq("mixed")
    expect(result.feedback.fetch("reviews").first).to include(
      "review_id" => 7, "author" => "paid-code-reviewer[bot]", "body" => "Fix the assertion."
    )
    expect(result.feedback.fetch("threads")).to be_empty
    fingerprint_payload = result.feedback.slice("reviews", "threads")
    fingerprint_payload["reviews"] = fingerprint_payload.fetch("reviews").map { |review| review.except("submitted_at") }
    expect(result.feedback.fetch("fingerprint")).to eq(Digest::SHA256.hexdigest(fingerprint_payload.to_json))
  end

  it "rejects a contradictory missing-implementation classification with defects" do # @spec TDD-PR-008
    response = instance_double(AgentHarness::Response, success?: true, output: JSON.generate(
      outcome: "missing_implementation", defects: [ { source_key: "review:7", body: "Fix the assertion." } ]
    ))
    allow(Llm::Request).to receive(:call).and_return(response)

    expect(described_class.call(project:, feedback:)).to be_nil
  end

  it "accepts coverage-only feedback without defects" do # @spec TDD-PR-011
    response = instance_double(AgentHarness::Response, success?: true, output: JSON.generate(
      outcome: "coverage_only", defects: []
    ))
    allow(Llm::Request).to receive(:call).and_return(response)

    expect(described_class.call(project:, feedback:)).to have_attributes(outcome: "coverage_only", feedback: nil)
  end
end
