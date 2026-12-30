# frozen_string_literal: true

require "rails_helper"
require "temporalio/client"

RSpec.describe SourceClosureRecoveryJob do
  include ActiveJob::TestHelper

  let(:client) { instance_double(Temporalio::Client) }
  let(:account) { create(:account) }
  let(:operator) { create(:user, :member, account:) }
  let(:project) { create(:project, source_closure_automatic_max_attempts: 3, source_closure_operator_max_attempts: 1, account:, created_by: operator, auto_pick_enabled: true) }
  let(:run) { create(:agent_run, project:, status: "running", branch_name: "paid/4886", result_commit_sha: "a" * 40) }
  let(:moved_revision_observation) do
    { expected_head_sha: "a" * 40, observed_head_sha: "b" * 40, comparison: "moved" }
  end

  before do
    PartialCloseouts::SourceClosureRecovery.park!(agent_run: run, category: "timeout", attempts: 3)
    allow(Paid).to receive(:temporal_client).and_return(client)
  end

  def park_moved_revision
    PartialCloseouts::SourceClosureRecovery.park!(agent_run: run, category: "branch_mismatch", attempts: 3,
      auto_retry: false, revision_observation: moved_revision_observation)
  end

  # @spec PARTIAL-CLOSEOUT-045
  it "starts recovery with the claimed revision metadata" do
    allow(client).to receive(:start_workflow)

    described_class.perform_now(run.id)

    expect(client).to have_received(:start_workflow).with(
      Workflows::SourceClosureRecoveryWorkflow,
      { agent_run_id: run.id, project_id: run.project_id, recovery_attempt: 1, goal: run.goal,
        commit_sha: "a" * 40, operator_authorized: false },
      id: "source-closure-recovery-#{run.id}-1", task_queue: Paid.agent_task_queue,
      execution_timeout: Workflows::SourceClosureRecoveryWorkflow::EXECUTION_TIMEOUT
    )
  end

  # @spec PARTIAL-CLOSEOUT-045
  it "releases its claim when Temporal cannot start the workflow" do
    error = Temporalio::Error::RPCError.new(
      "unavailable", code: Temporalio::Error::RPCError::Code::UNAVAILABLE, raw_grpc_status: nil
    )
    allow(client).to receive(:start_workflow).and_raise(error)

    expect {
      described_class.perform_now(run.id)
    }.to have_enqueued_job(described_class).with(run.id).and raise_error(Temporalio::Error::RPCError)
    expect(run.reload.reconciliation.dig("source_closure_recovery", "claimed_at")).to be_nil
  end

  # @spec PARTIAL-CLOSEOUT-045
  it "releases the persisted claim when loading its attempt fails" do
    reloads = 0
    allow(AgentRun).to receive(:find_by).and_return(run)
    allow(run).to receive(:reload).and_wrap_original do |original|
      reloads += 1
      raise ActiveRecord::ConnectionNotEstablished, "connection lost" if reloads == 2

      original.call
    end

    expect { described_class.perform_now(run.id) }.to raise_error(ActiveRecord::ConnectionNotEstablished)
    expect(run.reload.reconciliation.dig("source_closure_recovery", "claimed_at")).to be_nil
  end

  # @spec PARTIAL-CLOSEOUT-045
  it "does not steal an expired lease from a still-running durable workflow" do
    handle = instance_double(Temporalio::Client::WorkflowHandle)
    description = instance_double(Temporalio::Client::WorkflowExecution::Description,
      status: Temporalio::Client::WorkflowExecutionStatus::RUNNING)
    allow(client).to receive(:start_workflow)
    allow(client).to receive(:workflow_handle).with("source-closure-recovery-#{run.id}-1").and_return(handle)
    allow(handle).to receive(:describe).and_return(description)
    described_class.perform_now(run.id)

    travel 11.minutes do
      described_class.perform_now(run.id)
    end

    expect(client).to have_received(:start_workflow).once
    expect(run.reload.reconciliation.dig("source_closure_recovery", "recovery_attempt")).to eq(1)
  end

  # @spec PARTIAL-CLOSEOUT-061
  it "does not start a fourth automatic workflow after repeated recovery epochs" do
    allow(client).to receive(:start_workflow)
    handle = instance_double(Temporalio::Client::WorkflowHandle)
    description = instance_double(Temporalio::Client::WorkflowExecution::Description,
      status: Temporalio::Client::WorkflowExecutionStatus::COMPLETED)
    allow(client).to receive(:workflow_handle).and_return(handle)
    allow(handle).to receive(:describe).and_return(description)
    3.times do
      described_class.perform_now(run.id)
      PartialCloseouts::SourceClosureRecovery.park!(agent_run: run.reload, category: "timeout", attempts: 3)
    end

    described_class.perform_now(run.id)

    expect(client).to have_received(:start_workflow).exactly(3).times
    expect(run.reload.reconciliation.dig("source_closure_recovery", "stop_reason"))
      .to eq("automatic_recovery_budget_exhausted")
  end

  # @spec PARTIAL-CLOSEOUT-061
  it "claims a resumed recovery using its persisted retry marker" do
    run.update!(reconciliation: { "source_closure_recovery" => {
      "stop_reason" => "automatic_recovery_budget_exhausted", "failure_category" => "timeout", "recovery_attempt" => 3
    } })
    project.update!(source_closure_automatic_max_attempts: 20)
    allow(client).to receive(:start_workflow)
    handle = instance_double(Temporalio::Client::WorkflowHandle)
    allow(client).to receive(:workflow_handle).with("source-closure-recovery-#{run.id}-3").and_return(handle)
    allow(handle).to receive(:describe).and_raise(
      Temporalio::Error::RPCError.new("missing", code: Temporalio::Error::RPCError::Code::NOT_FOUND, raw_grpc_status: nil)
    )

    PartialCloseouts::SourceClosureRecovery.resume_automatic!(agent_run: run)
    retry_marker = run.reload.reconciliation.dig("source_closure_recovery", "next_retry_at")
    described_class.perform_now(run.id, expected_retry_at: retry_marker)

    expect(client).to have_received(:start_workflow).with(
      Workflows::SourceClosureRecoveryWorkflow,
      hash_including(agent_run_id: run.id, recovery_attempt: 4),
      id: "source-closure-recovery-#{run.id}-4", task_queue: Paid.agent_task_queue,
      execution_timeout: Workflows::SourceClosureRecoveryWorkflow::EXECUTION_TIMEOUT
    )
    expect(run.reload.reconciliation.dig("source_closure_recovery", "next_retry_at")).to be_nil
  end

  # @spec PARTIAL-CLOSEOUT-061
  it "stops delayed duplicate jobs for a legacy exhausted lineage before starting recovery" do
    run.update!(reconciliation: { "source_closure_recovery" => { "recovery_attempt" => 40 } })
    PartialCloseouts::SourceClosureRecovery.park!(agent_run: run, category: "timeout", attempts: 3)
    allow(client).to receive(:start_workflow)
    handle = instance_double(Temporalio::Client::WorkflowHandle)
    allow(client).to receive(:workflow_handle).and_return(handle)
    allow(handle).to receive(:describe).and_raise(
      Temporalio::Error::RPCError.new("missing", code: Temporalio::Error::RPCError::Code::NOT_FOUND, raw_grpc_status: nil)
    )

    described_class.perform_now(run.id)
    travel 11.minutes do
      described_class.perform_now(run.id)
    end

    expect(client).not_to have_received(:start_workflow)
    expect(run.reload.reconciliation.dig("source_closure_recovery", "stop_reason"))
      .to eq("automatic_recovery_budget_exhausted")
  end

  # @spec PARTIAL-CLOSEOUT-060
  it "records an operator-requested workflow separately from automatic recovery" do
    allow(client).to receive(:start_workflow)

    described_class.perform_now(run.id, operator_id: operator.id)

    expect(client).to have_received(:start_workflow).with(
      Workflows::SourceClosureRecoveryWorkflow,
      hash_including(agent_run_id: run.id, operator_authorized: true),
      id: "source-closure-recovery-#{run.id}-1", task_queue: Paid.agent_task_queue,
      execution_timeout: Workflows::SourceClosureRecoveryWorkflow::EXECUTION_TIMEOUT
    )
    expect(run.reload.reconciliation.dig("source_closure_recovery", "operator_recovery_attempt")).to eq(1)
    expect(run.reload.reconciliation.dig("source_closure_recovery", "automatic_recovery_attempt")).to eq(0)
  end

  # @spec PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-073
  it "binds an authorized moved-head recovery to the observed revision" do
    park_moved_revision
    allow(client).to receive(:start_workflow)
    described_class.perform_now(run.id, operator_id: operator.id, observed_revision: "b" * 40)

    expect(client).to have_received(:start_workflow).with(
      Workflows::SourceClosureRecoveryWorkflow,
      hash_including(commit_sha: "b" * 40, publication_commit_sha: "b" * 40, operator_authorized: true),
      id: "source-closure-recovery-#{run.id}-1", task_queue: Paid.agent_task_queue,
      execution_timeout: Workflows::SourceClosureRecoveryWorkflow::EXECUTION_TIMEOUT
    )
    recovery = run.reload.reconciliation.fetch("source_closure_recovery")
    expect(recovery).to include("commit_sha" => "a" * 40, "publication_commit_sha" => "b" * 40)
    expect(recovery.fetch("revision_disposition")).to include(
      "action" => "continue_observed",
      "revision" => "b" * 40,
      "authorized_by_id" => operator.id
    )
  end

  # @spec PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-073
  it "does not spend operator authority on a revision observed after queueing" do # @spec AGENT-RETRY-020
    park_moved_revision
    allow(client).to receive(:start_workflow)
    request = PartialCloseouts::RequestSourceClosureRecovery.call(agent_run: run, actor: operator, boundary: "ui")
    expect(request).to be_queued
    state = run.reload.reconciliation.deep_dup
    state.fetch("source_closure_recovery").fetch("revision_observation")["observed_head_sha"] = "c" * 40
    run.update!(reconciliation: state)
    perform_enqueued_jobs(only: described_class)
    expect(client).not_to have_received(:start_workflow)
    expect(run.reload.reconciliation.dig("source_closure_recovery", "operator_recovery_attempt")).to be_nil
  end

  it "does not let a duplicate recovery replace the claimed revision" do
    park_moved_revision
    allow(client).to receive(:start_workflow)
    handle = instance_double(Temporalio::Client::WorkflowHandle)
    description = instance_double(
      Temporalio::Client::WorkflowExecution::Description,
      status: Temporalio::Client::WorkflowExecutionStatus::RUNNING
    )
    allow(client).to receive(:workflow_handle).and_return(handle)
    allow(handle).to receive(:describe).and_return(description)

    described_class.perform_now(run.id, operator_id: operator.id, observed_revision: "b" * 40)
    described_class.perform_now(run.id, operator_id: operator.id, observed_revision: "b" * 40)

    expect(client).to have_received(:start_workflow).once
    expect(run.reload.reconciliation.dig("source_closure_recovery", "publication_commit_sha")).to eq("b" * 40)
  end
end
