# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::RecoveredAuditInput do
  let(:account) { create(:account) }
  let(:owner) { create(:user, account:) }
  let(:project) { create(:project, account:, created_by: owner, owner: "acme", repo: "alpha") }
  let(:issue) { create(:issue, project:, github_state: "open", paid_state: "completed") }
  let(:merged_pr) do
    create(:issue, :pull_request, project:, github_number: 5304, github_state: "closed",
      pr_review_phase: "merged", parent_issue: issue, body: "a" * 6_357, created_at: 2.days.ago)
  end

  before { merged_pr }

  # @spec PARTIAL-CLOSEOUT-071
  it "recognizes a formerly incomplete input that the current packet delivers complete" do
    record_incomplete_input_assessment!(project:, issue:)

    result = described_class.call(issue:)

    expect(result).to be_recovered
    expect(result.previous_reasons).to eq([ "merged_pr_body_truncated" ])
    expect(result.pr_numbers).to eq([ 5304 ])
  end

  # @spec PARTIAL-CLOSEOUT-071
  it "recovers the affected descriptions of a legacy reason-only record" do
    record_incomplete_input_assessment!(project:, issue:, components: nil)

    result = described_class.call(issue:)

    expect(result).to be_recovered
    expect(result.pr_numbers).to eq([ 5304 ])
  end

  # @spec PARTIAL-CLOSEOUT-071
  it "refuses an input the current packet still delivers incomplete" do
    merged_pr.update!(body: "a" * 72_001)
    record_incomplete_input_assessment!(project:, issue:)

    result = described_class.call(issue:)

    expect(result).not_to be_recovered
    expect(result.code).to eq(:input_incomplete)
  end

  # @spec PARTIAL-CLOSEOUT-071
  it "refuses an input whose residual component is still incomplete" do
    create(:issue, :pull_request, project:, github_number: 5305, github_state: "closed",
      pr_review_phase: "merged", parent_issue: issue, body: "", created_at: 2.days.ago)
    record_incomplete_input_assessment!(project:, issue:,
      reasons: [ "merged_pr_body_truncated", "merged_pr_body_missing" ])

    result = described_class.call(issue:)

    expect(result).not_to be_recovered
    expect(result.code).to eq(:input_incomplete)
  end

  # @spec PARTIAL-CLOSEOUT-071
  it "refuses a source that drifted away from the assessed evidence" do
    record_incomplete_input_assessment!(project:, issue:)
    merged_pr.update!(body: "a" * 6_358)

    result = described_class.call(issue:)

    expect(result).not_to be_recovered
    expect(result.code).to eq(:source_drift)
  end

  # @spec PARTIAL-CLOSEOUT-071
  it "refuses a changed approved intent" do
    record_incomplete_input_assessment!(project:, issue:)
    issue.update!(body: "Revised acceptance criteria")

    result = described_class.call(issue:)

    expect(result).not_to be_recovered
    expect(result.code).to eq(:intent_drift)
  end

  # @spec PARTIAL-CLOSEOUT-071
  it "refuses an assessment whose input was already complete" do
    record_complete_input_assessment!(project:, issue:)

    result = described_class.call(issue:)

    expect(result).not_to be_recovered
    expect(result.code).to eq(:input_complete)
  end

  # @spec PARTIAL-CLOSEOUT-071
  it "admits one recovery per recovered packet" do
    record_incomplete_input_assessment!(project:, issue:)
    assessment = PartialCloseouts::Assessment.call(issue)
    create(:issue_continuation_request, :consumed, issue:, project:, requested_by: owner,
      reason: "Report-only audit for the recovered input.",
      evidence: { "continuation_mode" => "acceptance_audit",
        "recovered_input" => { "source_revision" => assessment.source_revision,
          "intent_revision" => assessment.intent_revision } })

    result = described_class.call(issue:)

    expect(result).not_to be_recovered
    expect(result.code).to eq(:already_recovered)
  end

  # @spec PARTIAL-CLOSEOUT-071
  it "continues its own chain when a bounded retry claims the next attempt" do
    record_incomplete_input_assessment!(project:, issue:)
    assessment = PartialCloseouts::Assessment.call(issue)
    create(:issue_continuation_request, :consumed, issue:, project:, requested_by: owner,
      reason: "Report-only audit for the recovered input.",
      evidence: { "continuation_mode" => "acceptance_audit",
        "recovered_input" => { "source_revision" => assessment.source_revision,
          "intent_revision" => assessment.intent_revision } })

    result = described_class.call(issue:, continuing_recovery: true)

    expect(result).to be_recovered
  end
end
