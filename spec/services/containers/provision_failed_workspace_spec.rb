# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::Provision do # @spec CONTAINER-RUNTIME-092
  include_context "with stable project"

  let(:run) { create(:agent_run, :running, project:, goal: "create_pr", container_id: "owner", container_host: "remote") }
  let(:container) { instance_double(Docker::Container, id: "owner", info: { "State" => { "Running" => false } }, refresh!: true) }
  let(:volume) { instance_double(Docker::Volume) }
  let(:backend) { instance_double(Containers::Backends::Base, identifier: "remote", delete_container: true, get_volume: volume, delete_volume: true) }
  let(:service) { described_class.new(agent_run: run, worktree_path: nil) }

  before do
    service.instance_variable_set(:@container, container)
    allow(service).to receive_messages(backend:, exec_environment: [])
    allow(service).to receive(:release_preview_tunnel_reservation!).and_return(false)
  end

  it "preserves the named workspace when stopped-container preparation is invalidated" do
    service.send(:cleanup_execution_preparation, [ { "PAID_PREPARATION_TARGET" => "/tmp/settings" } ], env: {})

    expect(backend).to have_received(:delete_container).with(container, force: true, v: true)
    expect(backend).not_to have_received(:delete_volume)
    expect(run.reload.container_id).to be_nil
    expect(run).to be_container_retained
  end

  it "honors retention in ordinary cleanup and permits deletion after expiry" do
    run.update!(container_retained_until: 1.hour.from_now)
    service.cleanup(force: true)
    expect(backend).not_to have_received(:delete_volume)

    run.update!(container_id: nil)
    travel 2.hours do
      service.cleanup(force: true)
      expect(backend).to have_received(:delete_volume).with(volume)
    end
  end

  it "preserves a retained workspace when the model has no container left" do
    run.update!(status: "timeout", container_id: nil, container_retained_until: 1.hour.from_now)
    allow(Containers).to receive(:backend_for).with("remote").and_return(backend)

    run.cleanup_execution_environment(force: true)

    expect(backend).not_to have_received(:delete_volume)
  end

  it "reserves work on a public execution timeout without preparation writes" do
    allow(backend).to receive(:exec_in_container) do
      sleep 0.08
      [ [ "partial work" ], [], 0 ]
    end
    allow(service).to receive(:watchdog_poll_interval).and_return(10)

    expect { service.execute("controlled fixture", timeout: 0.02) }.to raise_error(described_class::TimeoutError)
    expect(run.reload).to be_container_retained
    run.update!(status: "timeout", completed_at: Time.current)
    service.cleanup(force: true)
    expect(backend).not_to have_received(:delete_volume)
    expect(run.reload.status).to eq("timeout")
  end

  it "does not mask the execution timeout when reservation storage fails" do
    allow(backend).to receive(:exec_in_container) do
      sleep 0.08
      [ [], [], 0 ]
    end
    allow(service).to receive_messages(watchdog_poll_interval: 10, apply_execution_preparation: [ {} ])
    expect(service).not_to receive(:cleanup_execution_preparation)
    allow(Containers::RetainFailedWorkspace).to receive(:call).and_raise(ActiveRecord::ConnectionNotEstablished)

    expect { service.execute("controlled fixture", timeout: 0.02) }.to raise_error(described_class::TimeoutError)
    expect(backend).not_to have_received(:delete_volume)
  end

  it "stops a late authentication failure without deleting its workspace" do
    run.update!(status: "auth_expired", completed_at: Time.current)
    allow(container).to receive(:info).and_return("State" => { "Running" => true })
    allow(backend).to receive(:stop_container).with(container, timeout: 0)

    service.cleanup(force: true)

    expect(backend).to have_received(:stop_container).with(container, timeout: 0)
    expect(backend).to have_received(:delete_container).with(container, force: true, v: true)
    expect(backend).not_to have_received(:delete_volume)
    expect(run.reload.status).to eq("auth_expired")
  end

  it "honors an explicit preservation request after the container reference is gone" do
    run.update!(container_id: nil)
    allow(Containers).to receive(:backend_for).with("remote").and_return(backend)
    run.cleanup_execution_environment(force: true, preserve_workspace_volume: true)
    expect(backend).not_to have_received(:delete_volume)
  end

  it "rechecks a concurrently reserved deadline before deleting the volume" do
    service
    AgentRun.find(run.id).update!(container_retained_until: 1.hour.from_now)
    service.cleanup(force: true)
    expect(backend).not_to have_received(:delete_volume)
  end

  it "does not delete a newer container owner's workspace during stale invalidation" do
    service
    AgentRun.find(run.id).update!(container_id: "new-owner")
    service.send(:cleanup_execution_preparation, [ {} ], env: {})
    expect(backend).not_to have_received(:delete_volume)
    expect(run.reload.container_id).to eq("new-owner")
  end

  def with_git_workspace
    Dir.mktmpdir("paid-retained-fixture") do |directory|
      workspace = File.join(directory, "workspace")
      FileUtils.mkdir_p(workspace)
      commands = [ [ "init", "-q" ], [ "config", "user.name", "Fixture" ],
        [ "config", "user.email", "fixture@example.test" ] ]
      commands.each do |args|
        _out, status = Open3.capture2e("git", "-C", workspace, *args)
        expect(status).to be_success
      end
      File.write(File.join(workspace, "result.txt"), "committed work")
      [ [ "add", "result.txt" ], [ "commit", "-qm", "fix: fixture result" ] ].each do |args|
        _out, status = Open3.capture2e("git", "-C", workspace, *args)
        expect(status).to be_success
      end
      revision, status = Open3.capture2e("git", "-C", workspace, "rev-parse", "HEAD")
      expect(status).to be_success
      File.write(File.join(workspace, "result.txt"), "uncommitted work")
      File.write(File.join(workspace, "new.txt"), "untracked work")
      yield workspace, revision
    end
  end

  it "preserves real committed and uncommitted Git contents until expiry" do
    with_git_workspace do |workspace, revision|
      allow(backend).to receive(:delete_volume) { FileUtils.remove_entry(workspace) }
      allow(Containers).to receive(:backend_for).with("remote").and_return(backend)

      service.send(:cleanup_execution_preparation, [ { "PAID_PREPARATION_TARGET" => "/tmp/settings" } ], env: {})
      run.update!(status: "timeout", completed_at: Time.current)
      run.cleanup_execution_environment(force: true)

      expect(Open3.capture2("git", "-C", workspace, "rev-parse", "HEAD").first).to eq(revision)
      expect(File.read(File.join(workspace, "result.txt"))).to eq("uncommitted work")
      expect(File.read(File.join(workspace, "new.txt"))).to eq("untracked work")
      expect(run.reload.result_commit_sha).to be_nil
      travel_to(run.container_retained_until + 1.minute) do
        run.cleanup_execution_environment(force: true)
        expect(File).not_to exist(workspace)
      end
    end
  end
end
