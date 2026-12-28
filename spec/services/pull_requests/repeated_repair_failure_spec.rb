# frozen_string_literal: true

require "rails_helper"

RSpec.describe PullRequests::RepeatedRepairFailure do
  let(:issue) { create(:issue, :pull_request) }

  def failed_repair(head: "first", focus: "review_feedback", error: "Post-run dependency lockfile validation failed: Unable to inspect dependency lockfiles")
    create(:agent_run, project: issue.project, issue:, source_pull_request_number: issue.github_number,
      trigger_type: "automatic", goal: "create_pr", focus:, expected_remote_head_sha: head,
      status: "failed", error_message: error, completed_at: Time.current)
  end

  # @spec AUTO-MERGE-021
  it "parks matching failures without blocking another revision or focus" do
    2.times { failed_repair }

    expect(described_class.call(issue:, head_sha: "first", focus: "review_feedback")[:reason]).to eq("lockfile_inspection")
    expect(described_class.call(issue:, head_sha: "second", focus: "review_feedback")).to be_nil
    expect(described_class.call(issue:, head_sha: "first", focus: "ci_fix")).to be_nil
  end

  it "attributes pre-checkout infrastructure failures to the admitted head" do
    2.times do
      run = failed_repair(head: nil, error: "Clone failed: /workspace/.git: No space left on device")
      run.update!(external_metadata: { "admitted_pr_head" => "first" })
    end

    expect(described_class.call(issue:, head_sha: "first", focus: "review_feedback")[:reason]).to eq("workspace_disk_full")
  end

  it "requires a successful manual attempt to release a parked focus" do
    2.times { failed_repair }
    manual = failed_repair
    manual.update!(trigger_type: "manual")

    expect(described_class.call(issue:, head_sha: "first", focus: "review_feedback")).to be_present

    manual.update!(status: "completed")
    expect(described_class.call(issue:, head_sha: "first", focus: "review_feedback")).to be_nil
  end

  it "does not park across an explicit reset" do
    failed_repair
    issue.update!(operational_failure_reset_at: Time.current)
    failed_repair

    expect(described_class.call(issue:, head_sha: "first", focus: "review_feedback")).to be_nil
  end
end
