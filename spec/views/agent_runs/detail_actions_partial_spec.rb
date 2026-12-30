# frozen_string_literal: true

require "rails_helper"

RSpec.describe "agent_runs/_detail_actions", :no_db, type: :view do
  let(:project) { Struct.new(:id).new(1) }
  let(:agent_run) do
    Struct.new(
      :id, :project, :status, :error_message, :diagnosis_status, :focus, :result_commit_sha, :trigger_type,
      :rate_limited_until,
      keyword_init: true
    ) do
      def finished? = true

      def paused? = false

      def auth_expired? = false

      def auth_provider = nil

      def container_host_selection = {}

      def selected_runner_only? = false

      def waiting_recovery? = status == "waiting_recovery"

      def automatic? = trigger_type == "automatic"

      def recoverable_rate_limited? = status == "rate_limited" && rate_limited_until.present?

      def retried? = status == "retried"

      def create_pr_goal? = false

      def implementation_work_produced? = false
    end.new(
      id: 123,
      project: project,
      status: "failed",
      error_message: nil,
      diagnosis_status: nil,
      focus: nil,
      result_commit_sha: nil,
      trigger_type: "automatic"
    )
  end
  let(:retry_runner_options) do
    [
      { runner_key: "claude", label: "Anthropic Claude CLI", current: true },
      { runner_key: "cursor", label: "Cursor AI", current: false }
    ]
  end

  before do
    allow(view).to receive(:dom_id).with(agent_run, :retry_menu_button).and_return("agent_run_123_retry_menu_button")
    allow(view).to receive(:dom_id).with(agent_run, :retry_menu).and_return("agent_run_123_retry_menu")
    allow(view).to receive(:retry_project_agent_run_path).with(project, agent_run).and_return("/projects/1/agent_runs/123/retry")
    allow(view).to receive(:diagnose_error_project_agent_run_path).with(project, agent_run).and_return("/projects/1/agent_runs/123/diagnose_error")
  end

  it "renders retry runner values in the select control" do
    render partial: "agent_runs/detail_actions", locals: {
      agent_run: agent_run,
      show_retry: true,
      retry_provider_options: retry_runner_options
    }

    fragment = Nokogiri::HTML.fragment(rendered)
    runner_values = fragment.css('form[action="/projects/1/agent_runs/123/retry"] select[name="runner"] option')
      .map { |option| option["value"] }

    expect(rendered).to include("Cursor AI")
    expect(rendered).to include("Anthropic Claude CLI (current)")
    expect(runner_values).to include("cursor")
    expect(runner_values).to include("claude")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "does not offer a recovery action without bounded recovery diagnostics" do
    agent_run.status = "waiting_recovery"
    allow(view).to receive(:retry_source_closure_project_agent_run_path).and_return("/projects/1/agent_runs/123/retry_source_closure")

    render partial: "agent_runs/detail_actions", locals: { agent_run:, show_retry: true }

    fragment = Nokogiri::HTML.fragment(rendered)
    expect(fragment.at_css("[data-when-waiting-recovery]")).to be_nil
  end

  it "does not offer reassessment for a manual conflict-repair run" do # @spec AUTO-MERGE-011
    agent_run.focus = "merge_conflict"
    agent_run.result_commit_sha = "a" * 40
    agent_run.trigger_type = "manual"

    render partial: "agent_runs/detail_actions", locals: { agent_run:, show_retry: true }

    expect(rendered).not_to include("Reassess conflict-repair scope")
  end

  # @spec AGENT-RETRY-020
  it "shows the scheduled resume time instead of a retry form for a parked rate-limited run" do
    agent_run.status = "rate_limited"
    agent_run.rate_limited_until = 10.minutes.from_now

    render partial: "agent_runs/detail_actions", locals: { agent_run:, show_retry: true }

    fragment = Nokogiri::HTML.fragment(rendered)
    expect(rendered).to include("scheduled to resume after")
    expect(fragment.at_css("form[action='/projects/1/agent_runs/123/retry']")).to be_nil
  end
end
