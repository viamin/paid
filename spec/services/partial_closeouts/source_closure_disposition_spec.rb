# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::SourceClosureDisposition do
  let(:issue) { create(:issue) }

  def assessment(criteria:, gaps: [])
    intent_revision = PartialCloseouts::Assessment.intent_revision_for(issue)
    {
      "gaps" => gaps,
      "criteria" => criteria,
      "criterion_inventory" => criteria.map { |entry| { "id" => entry.fetch("criterion"), "criterion" => entry.fetch("criterion") } },
      "criterion_inventory_source_revision" => intent_revision,
      "source_revision" => Issues::CloseoutEvidence.call(issue).digest,
      "intent_revision" => intent_revision,
      "assessed_at" => Time.current.iso8601
    }
  end

  it "permits closing only for current, fully satisfied criteria" do # @spec PARTIAL-CLOSEOUT-029
    result = described_class.call(issue: issue, assessment: assessment(criteria: [ { "criterion" => "live validation", "state" => "satisfied" } ]))

    expect(result.fetch("disposition")).to eq("close")
  end

  it "tracks a legacy assessment without its criterion inventory" do # @spec PARTIAL-CLOSEOUT-066
    payload = assessment(criteria: [ { "criterion" => "live validation", "state" => "satisfied" } ])
    payload.delete("criterion_inventory")

    expect(described_class.call(issue:, assessment: payload).fetch("disposition")).to eq("track")
  end

  it "tracks a current self-consistent verdict that omits a same-intent historical obligation" do # @spec PARTIAL-CLOSEOUT-066
    historical = assessment(criteria: [ { "criterion" => "publish the containing release", "state" => "unknown" } ])
    create(:agent_run, :completed, project: issue.project, issue:, goal: "analyze_issue",
      reconciliation: { "assessment" => historical })
    payload = assessment(criteria: [ { "criterion" => "native validation", "state" => "satisfied" } ])

    expect(described_class.call(issue:, assessment: payload).fetch("disposition")).to eq("track")
  end

  it "allows a complete current verdict that retains the same-intent historical obligation" do # @spec PARTIAL-CLOSEOUT-066
    historical = assessment(criteria: [ { "criterion" => "publish the containing release", "state" => "unknown" } ])
    create(:agent_run, :completed, project: issue.project, issue:, goal: "analyze_issue",
      reconciliation: { "assessment" => historical })
    payload = assessment(criteria: [ { "criterion" => "native validation", "state" => "satisfied" },
                                   { "criterion" => "publish the containing release", "state" => "satisfied" } ])

    expect(described_class.call(issue:, assessment: payload).fetch("disposition")).to eq("close")
  end

  it "tracks unavailable or partial evidence" do # @spec PARTIAL-CLOSEOUT-029
    result = described_class.call(issue: issue, assessment: assessment(
      criteria: [ { "criterion" => "live validation", "state" => "unknown" } ],
      gaps: [ { "criterion" => "live validation", "kind" => "human" } ]
    ))

    expect(result.fetch("disposition")).to eq("track")
  end

  it "tracks a changed evidence revision" do # @spec PARTIAL-CLOSEOUT-029
    result = described_class.call(issue: issue, assessment: assessment(criteria: [ { "criterion" => "live validation", "state" => "satisfied" } ]).merge("source_revision" => "stale"))

    expect(result.fetch("disposition")).to eq("track")
  end

  it "requires current-head cited evidence at the merge boundary" do # @spec PARTIAL-CLOSEOUT-050
    result = described_class.for_pull_request(
      issue:,
      head_sha: "current-head",
      verification_revision: "verification-revision",
      assessment: assessment(criteria: [ {
        "criterion" => "live validation", "state" => "satisfied", "evidence" => [ { "label" => "spec:42" } ]
      } ]).merge("pr_head_sha" => "current-head", "verification_revision" => "verification-revision")
    )

    expect(result.fetch("disposition")).to eq("close")
  end

  it "tracks an assessment from a different PR head" do # @spec PARTIAL-CLOSEOUT-050
    result = described_class.for_pull_request(
      issue:,
      head_sha: "new-head",
      verification_revision: "verification-revision",
      assessment: assessment(criteria: [ {
        "criterion" => "live validation", "state" => "satisfied", "evidence" => [ { "label" => "spec:42" } ]
      } ]).merge("pr_head_sha" => "old-head", "verification_revision" => "verification-revision")
    )

    expect(result.fetch("disposition")).to eq("track")
  end
end
