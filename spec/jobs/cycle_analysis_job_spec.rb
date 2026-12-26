# frozen_string_literal: true

require "rails_helper"

RSpec.describe CycleAnalysisJob do
  # @spec AUTO-PICK-QUEUE-016
  it "preserves cancellation while analysis is in progress" do
    run = cycle_run
    response = AgentHarness::Response.new(output: recommendation(run).to_json, exit_code: 0,
      duration: 1.0, provider: :codex)
    allow(Llm::Request).to receive(:call) do
      AgentRuns::Cancel.call(agent_run: run)
      response
    end
    stub_comments
    stub_live_issues(run)

    described_class.new.perform(run.id)

    expect(run.reload).to have_attributes(status: "cancelled", verification_result: {})
  end

  # @spec AUTO-PICK-QUEUE-019
  it "retains a successful repair when cancellation races with the GitHub write" do
    run = cycle_run
    response = AgentHarness::Response.new(output: recommendation(run).to_json, exit_code: 0,
      duration: 1.0, provider: :codex)
    allow(Llm::Request).to receive(:call).and_return(response)
    snapshot = run.external_metadata.fetch(CycleAnalyses::METADATA_KEY)
    source_edge = snapshot.fetch("effective_edges").first
    source = Issue.find(source_edge.fetch("from_issue_id"))
    target = Issue.find(source_edge.fetch("to_issue_id"))
    stub_comments
    stub_live_issues(run)
    stub_request(:get, "https://api.github.com/repos/#{source.project.full_name}/issues/#{source.github_number}")
      .to_return(status: 200, body: { body: dependency_declaration(target.github_number) }.to_json,
        headers: { "Content-Type" => "application/json" })
    stub_cancelling_patch(run)

    described_class.new.perform(run.id)

    repair = run.reload.verification_result.dig(CycleAnalyses::RESULT_KEY, "repair")
    expect(run.status).to eq("cancelled")
    expect(repair).to include("status" => "pending_sync", "reason" => "awaiting_github_synchronization")
    expect(repair.fetch("details")).to include("project_id" => source.project_id, "issue_number" => source.github_number)
  end

  # @spec AUTO-PICK-QUEUE-016
  it "performs the analysis in the run project's tenant context" do
    run = cycle_run
    response = AgentHarness::Response.new(output: recommendation(run).to_json, exit_code: 0,
      duration: 1.0, provider: :codex)
    allow(Llm::Request).to receive(:call) do
      expect(Current.account).to eq(run.project.account)
      response
    end
    stub_comments
    stub_live_issues(run)

    described_class.perform_now(run.id)

    expect(run.reload.status).to eq("completed")
  end

  # @spec AUTO-PICK-QUEUE-016
  it "preserves cancellation when in-progress analysis then fails" do
    run = cycle_run
    allow(Llm::Request).to receive(:call) do
      AgentRuns::Cancel.call(agent_run: run)
      raise AgentHarness::CommandExecutionError, "provider failed after cancellation"
    end
    stub_comments

    expect { described_class.new.perform(run.id) }
      .to raise_error(AgentHarness::CommandExecutionError)

    expect(run.reload).to have_attributes(status: "cancelled", error_message: nil)
  end

  # @spec AUTO-PICK-QUEUE-018
  it "sanitizes a provider failure before persisting it" do
    user = create(:user)
    project = create(:project, account: user.account, created_by: user)
    first = create(:issue, project:, github_state: "open")
    second = create(:issue, project:, github_state: "open")
    create_legacy_issue_dependency(issue: first, depends_on_issue: second)
    create_legacy_issue_dependency(issue: second, depends_on_issue: first)
    cycle = Issues::DependencyCycles.call(account: user.account).sole
    run = create(:agent_run, project:, initiating_user: user, status: "queued",
      goal: AgentRun::CYCLE_ANALYSIS_GOAL,
      external_metadata: { CycleAnalyses::METADATA_KEY => CycleAnalyses::Snapshot.call(cycle:) })
    secret = "ghp_#{"a" * 36}"
    response = AgentHarness::Response.new(output: "", exit_code: 1,
      error: "provider rejected #{secret}", duration: 1.0, provider: :codex)
    allow(Llm::Request).to receive(:call).and_return(response)
    stub_comments

    expect { described_class.new.perform(run.id) }.to raise_error(AgentHarness::CommandExecutionError)

    expect(run.reload.error_message).to include("[REDACTED:github_token]")
    expect(run.error_message).not_to include(secret)
  end

  # @spec AUTO-PICK-QUEUE-019
  it "reconciles a pending repair without analyzing or writing to GitHub again" do
    run = cycle_run
    run.update!(verification_result: { CycleAnalyses::RESULT_KEY => { "repair" => { "status" => "pending_sync" } } })
    IssueDependency.delete_all
    allow(Llm::Request).to receive(:call)

    described_class.perform_now(run.id)

    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.verification_result.dig(CycleAnalyses::RESULT_KEY, "repair"))
      .to include("status" => "resolved", "reason" => "synchronization_confirmed")
  end

  # @spec AUTO-PICK-QUEUE-025
  it "keeps an ambiguous automatic analysis stopped without a GitHub write" do
    run = automatic_cycle_run
    response = AgentHarness::Response.new(output: ambiguous_recommendation(run).to_json, exit_code: 0,
      duration: 1.0, provider: :codex)
    allow(Llm::Request).to receive(:call).and_return(response)
    stub_comments
    stub_live_issues(run)

    described_class.perform_now(run.id)

    repair = run.reload.verification_result.dig(CycleAnalyses::RESULT_KEY, "repair")
    expect(run.status).to eq("completed")
    expect(repair).to include("status" => "needs_operator_action", "reason" => "not_obvious")
  end

  # @spec AUTO-PICK-QUEUE-025 AUTO-PICK-QUEUE-019
  it "applies a safe automatic repair and waits for synchronization" do
    run = automatic_cycle_run
    response = AgentHarness::Response.new(output: recommendation(run).to_json, exit_code: 0,
      duration: 1.0, provider: :codex)
    allow(Llm::Request).to receive(:call).and_return(response)
    snapshot = run.external_metadata.fetch(CycleAnalyses::METADATA_KEY)
    source_edge = snapshot.fetch("effective_edges").first
    source = Issue.find(source_edge.fetch("from_issue_id"))
    target = Issue.find(source_edge.fetch("to_issue_id"))
    stub_comments
    stub_live_issues(run)
    stub_request(:get, "https://api.github.com/repos/#{source.project.full_name}/issues/#{source.github_number}")
      .to_return(status: 200, body: { body: dependency_declaration(target.github_number) }.to_json,
        headers: { "Content-Type" => "application/json" })
    stub_request(:patch, "https://api.github.com/repos/#{source.project.full_name}/issues/#{source.github_number}")
      .to_return(status: 200, body: "{}", headers: { "Content-Type" => "application/json" })

    described_class.perform_now(run.id)

    repair = run.reload.verification_result.dig(CycleAnalyses::RESULT_KEY, "repair")
    expect(run.status).to eq("completed")
    expect(repair).to include("status" => "pending_sync", "reason" => "awaiting_github_synchronization")
  end

  # @spec AUTO-PICK-QUEUE-025
  it "keeps a failed remote write visible for the operator" do
    run = automatic_cycle_run
    response = AgentHarness::Response.new(output: recommendation(run).to_json, exit_code: 0,
      duration: 1.0, provider: :codex)
    allow(Llm::Request).to receive(:call).and_return(response)
    snapshot = run.external_metadata.fetch(CycleAnalyses::METADATA_KEY)
    source_edge = snapshot.fetch("effective_edges").first
    source = Issue.find(source_edge.fetch("from_issue_id"))
    target = Issue.find(source_edge.fetch("to_issue_id"))
    stub_comments
    stub_live_issues(run)
    stub_request(:get, "https://api.github.com/repos/#{source.project.full_name}/issues/#{source.github_number}")
      .to_return(status: 200, body: { body: dependency_declaration(target.github_number) }.to_json,
        headers: { "Content-Type" => "application/json" })
    stub_request(:patch, "https://api.github.com/repos/#{source.project.full_name}/issues/#{source.github_number}")
      .to_return(status: 422, body: { message: "Validation Failed" }.to_json,
        headers: { "Content-Type" => "application/json" })

    described_class.perform_now(run.id)

    repair = run.reload.verification_result.dig(CycleAnalyses::RESULT_KEY, "repair")
    expect(run.status).to eq("completed")
    expect(repair).to include("status" => "needs_operator_action", "reason" => "github_write_failed")
  end

  def recommendation(run)
    snapshot = run.external_metadata.fetch(CycleAnalyses::METADATA_KEY)
    remaining_edges = snapshot.fetch("effective_edges").drop(1)
      .map { |edge| edge.slice("from_issue_id", "to_issue_id").symbolize_keys }
    {
      summary: "Review both declarations.",
      candidates: [ {
        declaration_changes: [ { edge_id: snapshot.fetch("effective_edges").first.fetch("id"), action: "remove" } ],
        evidence: [ "The declaration is obsolete." ],
        tradeoffs: [ "Work may become eligible sooner." ],
        missing_or_conflicting_intent: [],
        resulting_graph: { issue_ids: snapshot.fetch("issues").pluck("id"), edges: remaining_edges },
        acyclic: true
      } ]
    }
  end

  def dependency_declaration(number)
    <<~BODY
      <!-- paid:dependencies:start -->
      - Acceptance of ##{number}
      <!-- paid:dependencies:end -->
    BODY
  end

  def ambiguous_recommendation(run)
    snapshot = run.external_metadata.fetch(CycleAnalyses::METADATA_KEY)
    edges = snapshot.fetch("effective_edges")
    {
      summary: "Two removals could each break the loop.",
      candidates: edges.map do |edge|
        remaining = edges.reject { |candidate| candidate.fetch("id") == edge.fetch("id") }
          .map { |kept| kept.slice("from_issue_id", "to_issue_id").symbolize_keys }
        {
          declaration_changes: [ { edge_id: edge.fetch("id"), action: "remove" } ],
          evidence: [ "One declaration is obsolete." ],
          tradeoffs: [ "Either removal keeps the other direction blocked until synchronization." ],
          missing_or_conflicting_intent: [],
          resulting_graph: { issue_ids: snapshot.fetch("issues").pluck("id"), edges: remaining },
          acyclic: true
        }
      end
    }
  end

  def automatic_cycle_run
    user = create(:user, :owner)
    project = create(:project, account: user.account, created_by: user)
    first = create(:issue, project:, github_state: "open")
    second = create(:issue, project:, github_state: "open")
    create_legacy_issue_dependency(issue: first, depends_on_issue: second)
    create_legacy_issue_dependency(issue: second, depends_on_issue: first)
    cycle = Issues::DependencyCycles.call(account: user.account).sole
    CycleAnalyses::Start.call(cycle:, actor: user, trigger: :automatic).agent_run
  end

  def cycle_run
    user = create(:user)
    project = create(:project, account: user.account, created_by: user)
    first = create(:issue, project:, github_state: "open")
    second = create(:issue, project:, github_state: "open")
    create_legacy_issue_dependency(issue: first, depends_on_issue: second)
    create_legacy_issue_dependency(issue: second, depends_on_issue: first)
    cycle = Issues::DependencyCycles.call(account: user.account).sole
    create(:agent_run, project:, initiating_user: user, status: "queued",
      goal: AgentRun::CYCLE_ANALYSIS_GOAL,
      external_metadata: { CycleAnalyses::METADATA_KEY => CycleAnalyses::Snapshot.call(cycle:) })
  end

  def stub_comments
    stub_request(:get, %r{\Ahttps://api\.github\.com/repos/.*/issues/\d+/comments(?:\?.*)?\z})
      .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })
  end

  def stub_live_issues(run)
    snapshot = run.external_metadata.fetch(CycleAnalyses::METADATA_KEY)
    snapshot.fetch("issues").each do |issue|
      stub_request(:get, "https://api.github.com/repos/#{issue.fetch("project")}/issues/#{issue.fetch("number")}")
        .to_return(status: 200, body: { body: issue.fetch("body") }.to_json, headers: { "Content-Type" => "application/json" })
    end
  end

  def stub_cancelling_patch(run)
    stub_request(:patch, %r{\Ahttps://api\.github\.com/repos/.*/issues/\d+\z}).to_return do
      AgentRuns::Cancel.call(agent_run: run)
      { status: 200, body: "{}", headers: { "Content-Type" => "application/json" } }
    end
  end
end
