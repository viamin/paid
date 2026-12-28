# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Review reconciliation display", type: :view do
  let(:run) do
    create(:agent_run, status: "no_output", error_message: "no_changes", source_pull_request_number: 42,
      external_metadata: { "review_thread_assessment" => {
        "status" => "authorized", "head_sha" => "head", "resolution" => {
          "head_sha" => "head", "resolved_thread_ids" => [ "thread_1" ], "failed_count" => 0
        }
      } })
  end

  # @spec FOCUSED-RUN-017 FOCUSED-RUN-018
  it "shows a confirmed outcome in run details without presenting no_changes as an error" do
    render partial: "agent_runs/detail", locals: { agent_run: run, quality_metrics: [] }

    fragment = Nokogiri::HTML.fragment(rendered)
    expect(fragment.text).to include("No Output", "No Git changes", "Agent answer unknown", "1 review thread resolved")
    expect(fragment.css("h2").map(&:text)).not_to include("Error")
    expect(fragment.at_css("[data-agent-run-status]")["data-agent-run-status"]).to eq("no_output")
  end

  # @spec FOCUSED-RUN-017 FOCUSED-RUN-018
  it "shows the same outcome in dashboard activity" do
    render partial: "dashboard/activity_stream", locals: { activity_items: [ run ] }

    expect(rendered).to include("No Output", "No Git changes", "1 review thread resolved", "No Git changes.")
    expect(rendered).not_to include("no_changes")
  end
end
