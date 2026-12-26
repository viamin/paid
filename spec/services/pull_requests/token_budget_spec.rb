# frozen_string_literal: true

require "rails_helper"

RSpec.describe PullRequests::TokenBudget do
  let(:project) { create(:project, max_pr_auto_continue_tokens: 50_000_000) }
  let(:pull_request) { create(:issue, :pull_request, project: project, github_number: 42) }

  def record_automatic_usage!(tokens)
    create(:agent_run,
      project: project,
      issue: pull_request,
      source_pull_request_number: pull_request.github_number,
      trigger_type: "automatic",
      tokens_input: tokens,
      status: "completed")
  end

  # @spec PR-ESCALATION-034
  it "measures the recorded automatic-run usage against the effective limit" do
    record_automatic_usage!(20_000_000)

    budget = described_class.call(project: project, pr_number: pull_request.github_number, issue: pull_request)

    expect(budget[:used]).to eq(20_000_000)
    expect(budget[:limit]).to eq(50_000_000)
    expect(budget[:remaining]).to eq(30_000_000)
    expect(described_class.breached?(budget)).to be(false)
  end

  # @spec PR-ESCALATION-034
  it "reports a breach once the recorded usage reaches the limit" do
    record_automatic_usage!(50_000_000)

    budget = described_class.call(project: project, pr_number: pull_request.github_number, issue: pull_request)

    expect(budget[:used]).to eq(50_000_000)
    expect(budget[:remaining]).to eq(0)
    expect(described_class.breached?(budget)).to be(true)
  end

  # @spec PR-ESCALATION-007 @spec PR-ESCALATION-034
  it "includes the owner-granted allowance in the effective limit" do
    record_automatic_usage!(50_000_000)
    pull_request.update!(
      pr_auto_continue_token_limit_overridden_at: Time.current,
      pr_auto_continue_token_limit_override_usage: 50_000_000,
      pr_auto_continue_token_limit_override_allowance: 50_000_000
    )

    budget = described_class.call(project: project, pr_number: pull_request.github_number, issue: pull_request)

    expect(budget[:limit]).to eq(100_000_000)
    expect(budget[:remaining]).to eq(50_000_000)
    expect(described_class.breached?(budget)).to be(false)
  end

  # @spec PR-ESCALATION-034
  it "falls back to the project cap when the pull request record is missing" do
    budget = described_class.call(project: project, pr_number: 42)

    expect(budget[:limit]).to eq(50_000_000)
  end

  # @spec PR-ESCALATION-034
  it "names the budget it measured in the human-facing reason" do
    record_automatic_usage!(50_000_000)

    budget = described_class.call(project: project, pr_number: pull_request.github_number, issue: pull_request)

    expect(budget[:reason]).to eq("PR auto-continue token limit reached (50000000/50000000 recorded tokens)")
  end

  # @spec PR-ESCALATION-034
  it "counts only the pull request's own project" do
    other_project = create(:project)
    create(:agent_run,
      project: other_project,
      issue: create(:issue, :pull_request, project: other_project, github_number: pull_request.github_number),
      source_pull_request_number: pull_request.github_number,
      trigger_type: "automatic",
      tokens_input: 50_000_000,
      status: "completed")

    budget = described_class.call(project: project, pr_number: pull_request.github_number, issue: pull_request)

    expect(budget[:used]).to eq(0)
    expect(budget[:limit]).to eq(50_000_000)
  end
end
