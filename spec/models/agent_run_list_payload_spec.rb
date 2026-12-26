# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgentRun do
  include_context "with stable dashboard project"

  let(:assessment) do
    { "status" => "authorized", "head_sha" => "head", "resolution" => {
      "head_sha" => "head", "resolved_thread_ids" => [ "thread_1" ], "failed_count" => 0
    } }
  end
  let(:run) do
    create(:agent_run, project: project, status: "no_output", error_message: "no_changes",
      goal: "create_pr", source_pull_request_number: 42,
      external_metadata: { "review_thread_assessment" => assessment, "unrelated" => "private diagnostics" })
  end

  let(:outcome_cases) do
    base = { resolved_count: 0, failed_count: 0 }
    [
      [ nil, base.merge(status: "not_run") ],
      [ "invalid", base.merge(status: "not_run") ],
      [ {}, base.merge(status: "unknown") ],
      [ { "status" => "pending" }, base.merge(status: "pending") ],
      [ { "status" => "unavailable" }, base.merge(status: "unavailable") ],
      [ { "status" => "inconclusive" }, base.merge(status: "inconclusive") ],
      [ { "status" => "authorized" }, base.merge(status: "authorized") ],
      [ assessment.deep_merge("resolution" => { "head_sha" => "stale" }), base.merge(status: "authorized") ],
      [ assessment.deep_merge("resolution" => { "failed_count" => 2 }), { status: "partially_resolved", resolved_count: 1, failed_count: 2 } ],
      [ assessment.deep_merge("resolution" => { "failed_count" => 2, "resolved_thread_ids" => [] }), { status: "resolution_failed", resolved_count: 0, failed_count: 2 } ]
    ]
  end

  # @spec AGENT-RUNS-INDEX-003 FOCUSED-RUN-017
  it "retains reconciliation without unrelated payloads or another query" do
    listed = described_class.excluding_list_payload.find(run.id)

    expect(listed).not_to have_attribute(:external_metadata)
    expect(listed).not_to have_attribute(:streaming_turns_data)
    expect(listed["review_thread_assessment"]).to eq(assessment)
    expect(listed.attributes.to_json).not_to include("private diagnostics")
    queries = capture_queries { expect(ReviewThreads::FollowupAssessment.summary_for(listed)).to eq(ReviewThreads::FollowupAssessment.summary_for(run)) }
    expect(queries).to be_empty
  end

  # @spec FOCUSED-RUN-017
  it "preserves unresolved, partial and stale outcomes across projected and full records" do
    outcome_cases.each do |state, expected|
      run.update_columns(external_metadata: { "review_thread_assessment" => state })
      listed = described_class.excluding_list_payload.find(run.id)

      aggregate_failures(state.inspect) do
        expect(ReviewThreads::FollowupAssessment.summary_for(listed)).to eq(expected)
        expect(ReviewThreads::FollowupAssessment.summary_for(run)).to eq(expected)
      end
    end
  end

  [
    { status: "queued" },
    { status: "completed" },
    { error_message: "different failure" },
    { goal: "review" },
    { source_pull_request_number: nil }
  ].each do |attributes|
    # @spec AGENT-RUNS-INDEX-003 FOCUSED-RUN-017
    it "omits unused reconciliation payload for #{attributes.inspect}" do
      run.update_columns(attributes)

      listed = described_class.excluding_list_payload.find(run.id)

      expect(listed["review_thread_assessment"]).to be_nil
      expect(ReviewThreads::FollowupAssessment.summary_for(listed)).to be_nil
    end
  end
end
