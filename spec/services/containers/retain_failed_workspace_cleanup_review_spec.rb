# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::RetainFailedWorkspace do # @spec CONTAINER-RUNTIME-092
  include_context "with stable project"

  let(:run) { create(:agent_run, :failed, project:, started_at: 1.minute.ago, container_id: nil, container_host: "local") }
  let(:volume) { instance_double(Docker::Volume, id: "paid-workspace-#{run.id}") }
  let(:backend) do
    instance_double(Containers::Backends::Base, identifier: "local", remote?: false,
      all_host_identifiers: [ "local" ], owns_host?: false, get_volume: volume, delete_volume: true)
  end

  before { allow(Containers).to receive(:backend_for).with("local").and_return(backend) }

  it "reserves existing work when the targeted janitor is the first cleanup actor" do
    AgentRunResourceJanitorJob.new.perform(run.id)
    expect(backend).not_to have_received(:delete_volume)
    expect(run.reload).to be_container_retained
    expect(run.status).to eq("failed")
  end

  it "reserves a discovered orphan workspace before sweep deletion" do
    result = DockerOrphanCleanupJob.new.send(:cleanup_agent_workspace, volume, backend:)
    expect(result).to eq(:retained)
    expect(backend).not_to have_received(:delete_volume)
    expect(run.reload).to be_container_retained
  end

  it "reclaims the same reservation after expiry without extending it" do
    AgentRunResourceJanitorJob.new.perform(run.id)
    deadline = run.reload.container_retained_until
    expect(deadline).to be_present
    travel_to(deadline + 1.minute) do
      AgentRunResourceJanitorJob.new.perform(run.id)
      expect(backend).to have_received(:delete_volume).with(volume)
      expect(run.reload.container_retained_until).to eq(deadline)
    end
  end

  it "honors full diagnostic retention after a workspace-only reservation" do
    run.update!(container_id: "owner")
    described_class.call(agent_run: run, container_id: "owner", reason: "timeout")
    container = instance_double(Docker::Container, info: { "State" => { "Running" => false } })
    allow(backend).to receive(:get_container).with("owner").and_return(container)

    expect(Activities::RetainContainerActivity.new.execute(agent_run_id: run.id)[:retained]).to be(true)
    expect(run.reload.workspace_only_retention?).to be(false)
    expect(run.implementation_work_produced?).to be(true)
    expect(described_class.summary_for(run)["active"]).to be(true)
  end

  it "does not weaken an existing full diagnostic reservation" do
    run.update!(container_id: "owner", container_retained_until: 20.minutes.from_now)
    described_class.call(agent_run: run, container_id: "owner", reason: "timeout")
    expect(run.reload.workspace_only_retention?).to be(false)
  end

  it "rechecks a stale pool owner before deleting diagnostic resources" do
    run.update!(status: "completed", container_id: "owner")
    entry = create(:container_pool_entry, :claimed, project:, agent_run: run, container_id: "owner", container_host: "local")
    entry.agent_run
    AgentRun.find(run.id).update!(container_retained_until: 1.hour.from_now)
    allow(backend).to receive(:get_container).and_raise("must preserve diagnostic container")

    Containers::PoolManager.new(project:).remove_entry(entry, force: true)

    expect(backend).not_to have_received(:delete_volume)
    expect(entry.reload).to be_present
  end

  it "does not reserve a missing workspace or one on a different backend" do
    allow(backend).to receive(:get_volume).and_raise(Docker::Error::NotFoundError)
    AgentRunResourceJanitorJob.new.perform(run.id)
    expect(run.reload.container_retained_until).to be_nil
    run.update!(container_host: "other-host")
    expect(described_class.before_workspace_cleanup(agent_run: run,
      volume_name: volume.id, backend:)).to be(false)
    expect(run.reload.container_retained_until).to be_nil
  end

  it "preserves workspace-only mode if a full diagnostic stop fails" do
    run.update!(container_id: "owner")
    described_class.call(agent_run: run, container_id: "owner", reason: "timeout")
    deadline = run.reload.container_retained_until
    container = instance_double(Docker::Container, info: { "State" => { "Running" => true } })
    allow(backend).to receive(:get_container).and_return(container)
    allow(backend).to receive(:stop_container).and_raise(Docker::Error::ServerError, "unavailable")

    expect { Activities::RetainContainerActivity.new.execute(agent_run_id: run.id) }.to raise_error(Docker::Error::ServerError)
    expect(run.reload.workspace_only_retention?).to be(true)
    expect(run.container_retained_until).to eq(deadline)
  end

  it "does not report success or overwrite a new owner after stopping" do
    run.update!(container_id: "owner")
    described_class.call(agent_run: run, container_id: "owner", reason: "timeout")
    container = instance_double(Docker::Container, info: { "State" => { "Running" => false } })
    allow(backend).to receive(:get_container) do
      metadata = run.reload.external_metadata
      workspace = metadata.fetch("failed_workspace_retention").merge("workspace_only" => true)
      run.update!(container_id: "new-owner", external_metadata: metadata.merge(
        "failed_workspace_retention" => workspace, "diagnostic_retention_claim" => "new-owner"))
      container
    end

    expect(Activities::RetainContainerActivity.new.execute(agent_run_id: run.id)[:retained]).to be(false)
    expect(run.reload.container_id).to eq("new-owner")
    expect(run.external_metadata.dig("failed_workspace_retention", "workspace_only")).to be(true)
  end

  it "retries pool-runtime cleanup while retaining its workspace ownership" do
    run.update!(container_id: "owner")
    entry = create(:container_pool_entry, :claimed, project:, agent_run: run, container_id: "owner", container_host: "local")
    container = instance_double(Docker::Container, id: "owner",
      info: { "Labels" => { "paid.container_pool_entry_id" => entry.id.to_s } })
    allow(backend).to receive_messages(list_containers: [ container ], stop_container: true, delete_container: true)
    job = DockerOrphanCleanupJob.new

    expect(job.send(:cleanup_pool_containers, backend:)).to eq(1)
    expect(job.send(:cleanup_pool_containers, backend:)).to eq(1)
    expect(backend).to have_received(:delete_container).twice
    expect(backend).not_to have_received(:delete_volume)
    expect(entry.reload).to be_present
    expect(run.reload).to be_container_retained
  end

  it "does not roll back a newer same-deadline diagnostic claim" do
    run.update!(container_id: "owner")
    described_class.call(agent_run: run, container_id: "owner", reason: "timeout")
    deadline = run.reload.container_retained_until
    container = instance_double(Docker::Container, info: { "State" => { "Running" => true } })
    allow(backend).to receive(:get_container).and_return(container)
    allow(backend).to receive(:stop_container) do
      run.update!(external_metadata: run.reload.external_metadata.merge("diagnostic_retention_claim" => "newer"))
      raise Docker::Error::ServerError, "stop failed"
    end

    expect { Activities::RetainContainerActivity.new.execute(agent_run_id: run.id) }.to raise_error(Docker::Error::ServerError)
    expect(run.reload.external_metadata["diagnostic_retention_claim"]).to eq("newer")
    expect(run.container_retained_until).to eq(deadline)
    expect(run.workspace_only_retention?).to be(false)
  end

  it "protects the full diagnostic container while the stop is in progress" do
    run.update!(container_id: "owner")
    described_class.call(agent_run: run, container_id: "owner", reason: "timeout")
    state = { "State" => { "Running" => true } }
    container = instance_double(Docker::Container, info: state)
    allow(backend).to receive_messages(get_container: container, delete_container: true)
    allow(backend).to receive(:stop_container) do
      AgentRunResourceJanitorJob.new.perform(run.id)
      expect(backend).not_to have_received(:delete_container)
      state["State"]["Running"] = false
    end

    expect(Activities::RetainContainerActivity.new.execute(agent_run_id: run.id)[:retained]).to be(true)
  end

  it "keeps a diagnostically retained pool container referenced without scheduling destructive cleanup" do
    run.update!(container_id: "owner", container_retained_until: 1.hour.from_now)
    create(:container_pool_entry, :claimed, project:, agent_run: run, container_id: "owner", container_host: "local")
    allow(backend).to receive(:get_container).and_raise("must retain diagnostic container")

    result = Activities::CleanupContainerActivity.new.execute(agent_run_id: run.id)

    expect(result).to include(cleaned: false)
    expect(run.reload.container_id).to eq("owner")
    expect(ExecutionResource.environments.where(agent_run: run, state: "cleanup_pending")).not_to exist
  end

  it "does not clear or delete a resumed pool owner's resources from a stale cleanup" do
    run.update!(container_id: "owner")
    create(:container_pool_entry, :claimed, project:, agent_run: run, container_id: "owner", container_host: "local")
    AgentRun.find(run.id).update!(status: "running", container_id: "new-owner", started_at: Time.current)
    allow(backend).to receive(:get_container).and_raise("must preserve resumed owner")

    expect(run.cleanup_execution_environment(force: true)).to be(false)
    expect(run.reload.container_id).to eq("new-owner")
    expect(ExecutionResource.environments.where(agent_run: run, state: "cleanup_pending")).not_to exist
  end

  it "does not grant a fresh retention period to a historical terminal failure" do
    run.update!(started_at: 2.days.ago, completed_at: 1.day.ago)
    AgentRunResourceJanitorJob.new.perform(run.id)
    expect(backend).to have_received(:delete_volume).with(volume)
    expect(run.reload.container_retained_until).to be_nil
  end

  it "defers automatic cleanup of a running or claimed replacement owner" do
    run.update!(status: "running", container_id: "owner")
    allow(backend).to receive(:get_container).and_raise("must not touch an active owner")
    activity = Activities::CleanupContainerActivity.new
    expect(activity.execute(agent_run_id: run.id)).to include(cleaned: false)
    run.update!(status: "queued", temporal_workflow_id: "replacement-workflow")
    expect(activity.execute(agent_run_id: run.id)).to include(cleaned: false)
    expect(run.reload.container_id).to eq("owner")
  end

  it "recognizes the owning backend's recorded host aliases" do
    run.update!(container_host: "legacy-local")
    allow(backend).to receive(:all_host_identifiers).and_return([ "local", "legacy-local" ])
    expect(described_class.before_workspace_cleanup(agent_run: run, volume_name: volume.id, backend:)).to be(true)
    expect(run.reload).to be_container_retained
  end
end
