# frozen_string_literal: true

require "rails_helper"

RSpec.describe ApplicationHelper, :no_db do
  # @spec PARTIAL-CLOSEOUT-044
  it "renders waiting recovery distinctly from queued work" do
    badge = helper.agent_run_status_badge("waiting_recovery")

    expect(badge).to include("Waiting Recovery")
    expect(badge).to include("bg-amber-100")
  end

  # @spec FOCUSED-RUN-017
  it "shows confirmed thread resolution beside the unchanged execution status" do
    run = AgentRun.new(status: "no_output", error_message: "no_changes", goal: "create_pr", source_pull_request_number: 42,
      external_metadata: { "review_thread_assessment" => {
        "status" => "authorized", "head_sha" => "head", "resolution" => {
          "head_sha" => "head", "resolved_thread_ids" => [ "thread_1" ], "failed_count" => 0
        }
      } })

    badge = helper.agent_run_status_badge(run.status, run: run)

    expect(badge).to include("No Output", "No Git changes", "Agent answer unknown", "1 review thread resolved")
    expect(run.status).to eq("no_output")
  end

  # @spec FOCUSED-RUN-018
  it "separates a missing agent answer from no Git changes" do
    run = AgentRun.new(status: "no_output", error_message: "no_changes", goal: "create_pr", source_pull_request_number: 42,
      runners_attempted: [ { "success" => true, "execution_kind" => "main_agent" } ])

    expect(helper.agent_run_status_badge(run.status, run: run)).to include("No Output", "No Git changes",
      "No agent answer observed", "Review assessment not run")
  end

  # @spec FOCUSED-RUN-018
  it "renders an answer preserved by a timed-out attempt beside the unchanged status" do
    run = AgentRun.new(status: "no_output", error_message: "no_changes", goal: "create_pr", source_pull_request_number: 42,
      runners_attempted: [ { "success" => false, "error_type" => "timeout", "execution_kind" => "main_agent", "output_chars" => 400 } ])

    expect(helper.agent_run_status_badge(run.status, run: run)).to include("No Output", "No Git changes", "Agent answer recorded")
  end

  # @spec FOCUSED-RUN-017
  it "does not mistake authorization or a stale receipt for confirmed resolution" do
    run = AgentRun.new(status: "no_output", error_message: "no_changes", goal: "create_pr", source_pull_request_number: 42,
      external_metadata: { "review_thread_assessment" => {
        "status" => "authorized", "head_sha" => "new-head", "resolution" => {
          "head_sha" => "old-head", "resolved_thread_ids" => [ "thread_1" ], "failed_count" => 0
        }
      } })

    badge = helper.agent_run_status_badge(run.status, run: run)

    expect(badge).to include("Resolution approved")
    expect(badge).not_to include("thread resolved")
  end

  # @spec FOCUSED-RUN-017
  it "keeps unavailable assessment visible without implying successful resolution" do
    run = AgentRun.new(status: "no_output", error_message: "no_changes", goal: "create_pr", source_pull_request_number: 42,
      external_metadata: { "review_thread_assessment" => { "status" => "unavailable" } })

    expect(helper.agent_run_status_badge(run.status, run: run)).to include("Review assessment unavailable")
  end


  # @spec FOCUSED-RUN-017
  it "distinguishes partial resolution and pending reconciliation" do
    run = AgentRun.new(status: "no_output", error_message: "no_changes", goal: "create_pr", source_pull_request_number: 42,
      external_metadata: { "review_thread_assessment" => { "status" => "pending" } })
    expect(helper.agent_run_status_badge(run.status, run: run)).to include("Review reconciliation pending")

    run.external_metadata = { "review_thread_assessment" => { "status" => "authorized", "head_sha" => "head",
      "resolution" => { "head_sha" => "head", "resolved_thread_ids" => [ "thread_1" ], "failed_count" => 1 } } }
    expect(helper.agent_run_status_badge(run.status, run: run)).to include("1 review thread resolved; 1 failed")

    run.external_metadata["review_thread_assessment"]["resolution"]["resolved_thread_ids"] = []
    expect(helper.agent_run_status_badge(run.status, run: run)).to include("Thread resolution failed")
  end
end
