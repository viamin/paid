# frozen_string_literal: true

require "rails_helper"
require "temporalio/client"

RSpec.describe StaleRunDetectorJob do # @spec TEMPORAL-ORCHESTRATION-032
  let(:project) { create(:project) }
  let(:workflow_status) { Temporalio::Client::WorkflowExecutionStatus::FAILED }
  let(:description) { instance_double(Temporalio::Client::WorkflowExecution::Description, status: workflow_status) }
  let(:handle) { instance_double(Temporalio::Client::WorkflowHandle, describe: description) }
  let(:client) { instance_double(Temporalio::Client, workflow_handle: handle) }
  let!(:run) { cleaned_run("terminal-workflow") }

  before do
    allow(Paid).to receive(:temporal_client).and_return(client)
  end

  def cleaned_run(workflow_id)
    create(:agent_run, :running, project: project, started_at: 5.minutes.ago,
      temporal_workflow_id: workflow_id, container_id: nil, service_container_ids: [],
      result_commit_sha: "a" * 40,
      external_metadata: { "conflict_repair_scope_assessment" => { "status" => "unavailable" } }).tap do |record|
      %w[cleanup_execution_environment cleanup_services cleanup_worktree].each do |key|
        create(:agent_run_phase, agent_run: record, phase_key: key, status: "completed")
      end
    end
  end

  it "settles a failed workflow after cleanup without timing out the run or renewing its history" do
    metadata = run.external_metadata.deep_dup
    counters = run.attributes.slice("stale_requeue_count", "stale_skip_count", "result_commit_sha")
    expect(handle).not_to receive(:cancel)
    expect(handle).not_to receive(:terminate)
    expect(client).not_to receive(:start_workflow)

    expect { described_class.perform_now }.to have_enqueued_job(ProcessRunQueueJob)

    expect(run.reload.status).to eq("failed")
    expect(run.completed_at).to be_present
    expect(run.error_message).to include("Temporal workflow failed")
    expect(run.external_metadata).to eq(metadata)
    expect(run.attributes.slice(*counters.keys)).to eq(counters)
    expect(run.issue.reload.paid_state).to eq("failed")
  end

  it "does not publish a second terminal outcome on another sweep" do
    described_class.perform_now
    completed_at = run.reload.completed_at

    expect { described_class.perform_now }.not_to have_enqueued_job(ProcessRunQueueJob)

    expect(run.reload.status).to eq("failed")
    expect(run.completed_at).to eq(completed_at)
    expect(handle).to have_received(:describe).once
  end

  it "preserves an existing human decision on the issue" do
    run.issue.update!(paid_state: "manual_review", manual_review_reason: "Owner decision required")

    described_class.perform_now

    expect(run.reload.status).to eq("failed")
    expect(run.issue.reload.paid_state).to eq("manual_review")
    expect(run.issue.manual_review_reason).to eq("Owner decision required")
  end

  it "refuses a changed workflow identity after the external read" do
    allow(handle).to receive(:describe) do
      run.update!(temporal_workflow_id: "new-workflow")
      description
    end

    described_class.perform_now

    expect(run.reload.status).to eq("running")
    expect(run.temporal_workflow_id).to eq("new-workflow")
  end

  it "preserves a completion that races with the external read" do
    allow(handle).to receive(:describe) do
      run.update!(status: "completed", completed_at: Time.current)
      description
    end

    described_class.perform_now

    expect(run.reload.status).to eq("completed")
  end

  it "pins the stored execution run ID when observing workflow status" do
    run.update!(temporal_run_id: "recorded-execution")

    described_class.perform_now

    expect(client).to have_received(:workflow_handle).with("terminal-workflow", run_id: "recorded-execution")
  end

  it "refuses a changed execution run ID after the external read" do
    allow(handle).to receive(:describe) do
      run.update!(temporal_run_id: "new-execution")
      description
    end

    described_class.perform_now

    expect(run.reload.status).to eq("running")
    expect(run.temporal_run_id).to eq("new-execution")
  end

  it "defers unavailable workflow observations without sending commands" do
    allow(handle).to receive(:describe).and_raise(Temporalio::Error::RPCError.new(
      "unavailable", code: Temporalio::Error::RPCError::Code::UNAVAILABLE, raw_grpc_status: nil))

    described_class.perform_now

    expect(run.reload.status).to eq("running")
    expect(run.completed_at).to be_nil
  end

  it "retains resource ownership acquired during the workflow observation" do
    allow(handle).to receive(:describe) do
      run.update!(container_id: "new-container")
      description
    end

    described_class.perform_now

    expect(run.reload.status).to eq("running")
    expect(run.container_id).to eq("new-container")
  end

  it "rechecks the latest cleanup outcome after observing the workflow" do
    allow(handle).to receive(:describe) do
      create(:agent_run_phase, agent_run: run, phase_key: "cleanup_services", status: "failed")
      description
    end

    described_class.perform_now

    expect(run.reload.status).to eq("running")
  end

  [
    Temporalio::Client::WorkflowExecutionStatus::RUNNING,
    Temporalio::Client::WorkflowExecutionStatus::COMPLETED,
    Temporalio::Client::WorkflowExecutionStatus::CANCELED,
    Temporalio::Client::WorkflowExecutionStatus::TIMED_OUT
  ].each do |status|
    it "leaves unsupported workflow status #{status} to its existing lifecycle" do
      allow(description).to receive(:status).and_return(status)

      described_class.perform_now

      expect(run.reload.status).to eq("running")
    end
  end

  it "preserves completion-verification ownership" do
    run.mark_completion_withheld!({})

    described_class.perform_now

    expect(run.reload.status).to eq("running")
    expect(client).not_to have_received(:workflow_handle)
  end

  it "does not treat an earlier cleanup success as the latest outcome" do
    create(:agent_run_phase, agent_run: run, phase_key: "cleanup_worktree", status: "failed")

    described_class.perform_now

    expect(run.reload.status).to eq("running")
    expect(client).not_to have_received(:workflow_handle)
  end

  it "retains a run whose container identity remains owned" do
    run.update!(container_id: "retained-container")

    described_class.perform_now

    expect(run.reload.status).to eq("running")
    expect(client).not_to have_received(:workflow_handle)
  end

  it "preserves cleaned worktree and service history while settling the failed run" do
    worktree = create(:worktree, :cleaned, project: project, agent_run: run)
    run.update!(worktree_path: worktree.path, service_environment: { "DATABASE_URL" => "postgresql://test/history" })
    history = run.attributes.slice("worktree_path", "service_environment")
    cleaned_at = worktree.reload.cleaned_at
    expect(Containers::ServiceProvisioner).not_to receive(:new)

    described_class.perform_now

    expect(run.reload.status).to eq("failed")
    expect(run.attributes.slice(*history.keys)).to eq(history)
    expect(worktree.reload).to have_attributes(status: "cleaned", cleaned_at: cleaned_at)
  end

  it "does not observe a workflow while its worktree is active" do
    worktree = create(:worktree, project: project, agent_run: run)
    run.update!(worktree_path: worktree.path)

    described_class.perform_now

    expect(run.reload.status).to eq("running")
    expect(client).not_to have_received(:workflow_handle)
  end

  it "preserves worktree ownership acquired during the external read" do
    worktree = create(:worktree, :cleaned, project: project, agent_run: run)
    run.update!(worktree_path: worktree.path)
    allow(handle).to receive(:describe) do
      worktree.update!(status: "active", cleaned_at: nil)
      description
    end

    described_class.perform_now

    expect(run.reload.status).to eq("running")
    expect(worktree.reload.status).to eq("active")
  end

  it "bounds fresh status reads and disables RPC retries" do
    described_class.perform_now

    expect(handle).to have_received(:describe).with(rpc_options: have_attributes(timeout: be <= 5, override_retry: false))
  end

  it "inspects at most five candidates per sweep without changing execution limits" do
    5.times { |index| cleaned_run("other-workflow-#{index}") }

    described_class.perform_now

    expect(client).to have_received(:workflow_handle).exactly(5).times
    expect(project.agent_runs.where(status: "failed").count).to eq(5)
    expect(project.agent_runs.where(status: "running").count).to eq(1)
  end
end
