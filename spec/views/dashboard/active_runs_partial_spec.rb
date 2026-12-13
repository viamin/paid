# frozen_string_literal: true

require "rails_helper"

RSpec.describe "dashboard/_active_runs", :no_db, type: :view do
  let(:project) { Struct.new(:full_name).new("acme/platform") }
  let(:issue) { Struct.new(:github_number, :title).new(42, "Show priority for active runs") }
  let(:run) do
    Struct.new(
      :status,
      :container_host,
      :project,
      :issue,
      :custom_prompt,
      :source_pull_request_number,
      :id,
      :goal,
      :focus,
      :model_selection,
      :started_at,
      :duration,
      keyword_init: true
    ).new(
      status: "running",
      container_host: "hetzner-trial",
      project: project,
      issue: issue,
      custom_prompt: nil,
      source_pull_request_number: nil,
      id: 123,
      goal: "create_pr",
      focus: "general",
      model_selection: nil,
      started_at: nil,
      duration: nil
    )
  end

  before do
    allow(view).to receive(:dom_id).with(run, :dashboard_row).and_return("agent_run_123_dashboard_row")
    allow(view).to receive(:agent_run_status_badge).with("running").and_return('<span>Running</span>'.html_safe)
    allow(view).to receive(:agent_run_priority_badge).with(run).and_return('<span>2 - P1</span>'.html_safe)
    allow(view).to receive(:agent_run_context_display).with(run).and_return('<span class="context-label">Issue #42</span>'.html_safe)
    allow(view).to receive(:agent_run_goal_display).with(run).and_return('<span class="goal-label">PR Creation</span>'.html_safe)
    allow(view).to receive(:agent_run_focus_badge).with(run).and_return(nil)
    allow(view).to receive(:agent_run_runner_display).with(run, anything).and_return("Codex")
    allow(view).to receive(:project_member_path).with(project).and_return("/projects/1")
    allow(view).to receive(:project_agent_run_member_path).with(project, run).and_return("/projects/1/agent_runs/123")
    allow(view).to receive(:dashboard_cancel_agent_run_member_path).with(run).and_return("/dashboard/runs/123/cancel")
  end

  it "renders the priority column and shared helper output" do
    render partial: "dashboard/active_runs", locals: { active_runs: [ run ] }

    fragment = Nokogiri::HTML.fragment(rendered)
    headers = fragment.css("thead th").map { |header| header.text.squish }
    row = fragment.at_css("tr#agent_run_123_dashboard_row")

    expect(headers).to include("Priority")
    expect(headers).to include("Environment")
    expect(row.css("td")[headers.index("Environment")].text.squish).to eq("hetzner-trial")
    expect(row).to be_present
    expect(row.text).to include("2 - P1")
    expect(row.text).to include("Issue #42")
    expect(row.text).to include("PR Creation")
    expect(row.css("a").find { |a| a.text == "View" }["class"]).to include("min-h-11")
    expect(row.css("button").find { |b| b.text == "Cancel" }["class"]).to include("min-h-11")
  end

  it "renders the focus badge alongside the goal label when the run is focused" do
    allow(view).to receive(:dom_id).with(run, :dashboard_row).and_return("agent_run_123_dashboard_row")
    allow(view).to receive(:agent_run_focus_badge).with(run).and_return('<span class="focus-badge">Review Feedback</span>'.html_safe)

    render partial: "dashboard/active_run_row", locals: { run: run, runner_displays: {} }

    row = Nokogiri::HTML.fragment(rendered).at_css("tr#agent_run_123_dashboard_row")
    expect(row).to be_present
    expect(row.text).to include("PR Creation")
    expect(row.text).to include("Review Feedback")
    expect(row.at_css(".focus-badge")).to be_present
  end

  # @spec AGENT-RUNS-INDEX-006
  it "escapes the stored environment identifier" do
    run.container_host = "<script>alert(1)</script>"

    render partial: "dashboard/active_run_row", locals: { run: run, runner_displays: {} }

    expect(Nokogiri::HTML.fragment(rendered).css("script")).to be_empty
    expect(rendered).to include("&lt;script&gt;")
  end

  it "omits the focus badge when the run is general" do
    render partial: "dashboard/active_run_row", locals: { run: run, runner_displays: {} }

    row = Nokogiri::HTML.fragment(rendered).at_css("tr#agent_run_123_dashboard_row")
    expect(row).to be_present
    expect(row.text).not_to include("Review Feedback")
  end

  it "renders the context label as a sibling of <details> so it stays visible while details is closed" do
    wrapped = '<details class="relative inline-block">' \
      '<summary>icon</summary>' \
      '<span id="context_123" role="tooltip">Fix the login bug</span>' \
      '</details>'.html_safe
    inner_link = '<a href="https://github.com/o/r/issues/42" target="_blank" rel="noopener noreferrer" ' \
      'class="text-indigo-600 hover:text-indigo-900" title="Fix the login bug" ' \
      'aria-describedby="context_123">Issue #42</a>'.html_safe
    helper_output = "<span class=\"inline-flex items-center gap-1 relative\">#{inner_link}#{wrapped}</span>".html_safe
    allow(view).to receive(:agent_run_context_display).with(run).and_return(helper_output)

    render partial: "dashboard/active_run_row", locals: { run: run, runner_displays: {} }

    row = Nokogiri::HTML.fragment(rendered).at_css("tr#agent_run_123_dashboard_row")
    expect(row).to be_present
    details = row.at_css("details")
    expect(details).to be_present
    expect(row.at_css("a").ancestors).not_to include(details)
  end
end
