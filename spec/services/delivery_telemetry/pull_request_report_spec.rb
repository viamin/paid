# frozen_string_literal: true

require "rails_helper"

RSpec.describe DeliveryTelemetry::PullRequestReport do
  let(:issue) { create(:issue, :pull_request, github_state: "open", github_created_at: 1.hour.ago) }

  # @spec DELIVERY-TELEMETRY-006
  it "coalesces unchanged observations and preserves a later head and manual timing" do
    recorder = DeliveryTelemetry::RecordPullRequestObservation
    2.times { recorder.call(issue:, head_sha: "first", outcome: "incomplete", details: { checks_status: "pending" }) }
    recorder.call(issue:, head_sha: "second", outcome: "evaluated", details: { decisions: [ "merge" ] })
    create(:agent_run, project: issue.project, issue:, source_pull_request_number: issue.github_number,
      goal: "review", trigger_type: "manual", expected_remote_head_sha: "second",
      queue_entered_at: 10.minutes.ago, started_at: 5.minutes.ago)

    row = described_class.call(project: issue.project).fetch(:pull_requests).sole
    expect(row).to include(state: "open", merged_at: nil, manual_followup_count: 1)
    expect(row[:observed_intervals].pluck(:head_sha)).to eq(%w[first second])
    expect(row[:runs].sole).to include(head_sha: "second", queue_seconds: be_within(1).of(300), execution_seconds: nil)
  end
end
