# frozen_string_literal: true

require "rails_helper"

RSpec.describe MainCi::Dispatch do
  let(:revision) { "e" * 40 }
  let(:project) { create(:project, review_settings: { "main_ci_recovery" => {
    "enabled" => true, "required_workflows" => [ ".github/workflows/ci.yml" ], "executor_revision" => revision
  } }) }
  let(:client) { instance_double(GithubClient, check_run_log: "") }
  let(:state) { MainCiState.create!(project: project, account: project.account, status: "failing",
    failed_sha: "a" * 40, verified_sha: "b" * 40, failed_at: Time.current, episode_key: SecureRandom.uuid,
    evidence: { "failed_runs" => [ { "id" => 101, "run_attempt" => 1 } ], "failure_context" => "RSpec test failed" }) }

  before do
    stub_const("ENV", ENV.to_h.merge("PAID_EXECUTOR_REVISION" => revision))
    allow(AgentRuns::RunnerResolver).to receive(:call).and_return([ nil, "claude_code" ])
  end

  # @spec MAIN-CI-003 MAIN-CI-004 MAIN-CI-007
  it "queues one isolated repair with baseline and bounded recovery instructions" do
    expect { 2.times { described_class.call(state: state, client: client) } }.to change(AgentRun, :count).by(1)
    run = state.reload.repair_run
    expect(run.goal).to eq("create_pr")
    expect(run.custom_prompt).to include("b" * 40, "Never reset main", "all normal checks", "untrusted diagnostic data")
    expect(run.external_metadata["main_ci_episode"]).to eq(state.episode_key)
    expect(state.dispatched_at).to be_present
  end

  # @spec MAIN-CI-003
  it "keeps the blocker without dispatch on an unverified executor" do
    stub_const("ENV", ENV.to_h.merge("PAID_EXECUTOR_REVISION" => "f" * 40))
    expect { described_class.call(state: state, client: client) }.not_to change(AgentRun, :count)
    expect(state.reload).to be_blocked
  end

  # @spec MAIN-CI-007
  it "does not dispatch after the owner disables recovery on a separately loaded project" do
    held_state = state
    settings = project.review_settings.deep_dup
    settings.fetch("main_ci_recovery")["enabled"] = false
    Project.find(project.id).update!(review_settings: settings)

    expect(client).not_to receive(:rerun_workflow_run)
    expect { described_class.call(state: held_state, client: client) }.not_to change(AgentRun, :count)
    expect(held_state.reload.dispatch_count).to eq(0)
  end

  # @spec MAIN-CI-003
  it "commits one infrastructure retry claim before I/O and does not duplicate an ambiguous request" do
    state.update!(evidence: state.evidence.merge("failure_context" => "network error ECONNRESET"))
    allow(client).to receive(:rerun_workflow_run).and_raise(GithubClient::Error, "ambiguous timeout")
    expect { described_class.call(state: state, client: client) }.to raise_error(GithubClient::Error)
    expect(state.reload.evidence.fetch("retried_run_ids")).to eq([ 101 ])
    expect { described_class.call(state: state, client: client) }.not_to change(AgentRun, :count)
    expect(client).to have_received(:rerun_workflow_run).once
  end

  # @spec MAIN-CI-003 MAIN-CI-006
  it "retries every job once so successful shard receipts share the new attempt" do
    state.update!(evidence: state.evidence.merge("failure_context" => "network error ECONNRESET"))
    request = stub_request(:post, "https://api.github.com/repos/#{project.full_name}/actions/runs/101/rerun")
      .to_return(status: 201, body: "{}", headers: { "Content-Type" => "application/json" })
    retry_client = GithubClient.new(token: "main-ci-test-token")

    expect { 2.times { described_class.call(state: state, client: retry_client) } }.not_to change(AgentRun, :count)
    expect(request).to have_been_requested.once
    expect(state.reload.evidence.fetch("retried_run_ids")).to eq([ 101 ])
  end

  context "when a claimed infrastructure retry outlives its request grace period" do
    let(:observed_retry) { { id: 101, status: "in_progress", conclusion: nil, run_attempt: 2 } }

    before do
      state.update!(status: "retrying", evidence: state.evidence.merge(
        "failure_context" => "network error ECONNRESET", "retried_run_ids" => [ 101 ],
        "retried_run_attempts" => { "101" => 1 }, "rerun_requested_at" => 6.minutes.ago.iso8601))
      allow(client).to receive(:actions_run).with(project.full_name, 101).and_return(observed_retry)
    end

    # @spec MAIN-CI-003
    it "waits for the active retry without another retry or coding repair" do
      expect(client).not_to receive(:rerun_workflow_run)

      expect { described_class.call(state: state, client: client) }.not_to change(AgentRun, :count)
      expect(state.reload.status).to eq("retrying")
    end

    # @spec MAIN-CI-003
    it "keeps unavailable retry evidence from authorizing coding" do
      allow(client).to receive(:actions_run).and_raise(GithubClient::Error, "unavailable")

      expect { described_class.call(state: state, client: client) }.not_to change(AgentRun, :count)
      expect(state.reload.dispatch_count).to eq(0)
    end

    # @spec MAIN-CI-003
    it "waits for reconciliation after the observed retry succeeds" do
      observed_retry.merge!(status: "completed", conclusion: "success")

      expect { described_class.call(state: state, client: client) }.not_to change(AgentRun, :count)
      expect(state.reload).to be_blocked
    end

    # @spec MAIN-CI-003
    it "does not use another run's terminal failure" do
      observed_retry.merge!(id: 202, status: "completed", conclusion: "failure")

      expect { described_class.call(state: state, client: client) }.not_to change(AgentRun, :count)
    end

    # @spec MAIN-CI-003
    it "admits one bounded coding repair after a confirmed terminal failure" do
      observed_retry.merge!(status: "completed", conclusion: "failure")

      expect { 2.times { described_class.call(state: state, client: client) } }.to change(AgentRun, :count).by(1)
      expect(state.reload.dispatch_count).to eq(1)
    end

    # @spec MAIN-CI-007
    it "refreshes owner opt-in after observing the retry" do
      allow(client).to receive(:actions_run) do
        settings = project.review_settings.deep_dup
        settings.fetch("main_ci_recovery")["enabled"] = false
        Project.find(project.id).update!(review_settings: settings)
        observed_retry.merge(status: "completed", conclusion: "failure")
      end

      expect { described_class.call(state: state, client: client) }.not_to change(AgentRun, :count)
    end
  end

  # @spec MAIN-CI-003
  it "preserves budget stops and bounds failed repair attempts" do
    allow(CostBudgets::Check).to receive(:call).with(project).and_return({ allowed: false })
    expect { described_class.call(state: state, client: client) }.not_to change(AgentRun, :count)
    allow(CostBudgets::Check).to receive(:call).with(project).and_return({ allowed: true })
    2.times do
      described_class.call(state: state, client: client)
      state.reload.repair_run.update!(status: "failed")
    end
    expect { described_class.call(state: state, client: client) }.not_to change(AgentRun, :count)
    expect(state.reload).to be_blocked
  end
end
