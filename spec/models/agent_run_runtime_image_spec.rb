# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgentRun do
  describe "#record_runtime_image_selection!" do
    it "persists runtime image metadata on the run" do
      agent_run = create(:agent_run)

      agent_run.record_runtime_image_selection!(
        "requested_image" => "paid-agent:latest",
        "resolved_image" => "ghcr.io/acme/paid-agent@sha256:#{'a' * 64}",
        "digest" => "sha256:#{'a' * 64}",
        "architecture" => "amd64",
        "registry" => "ghcr.io",
        "repository" => "acme/paid-agent",
        "provenance_reference" => "base-amd64-2026-08-17"
      )

      expect(agent_run.reload.external_metadata["runtime_image"]).to include(
        "requested_image" => "paid-agent:latest",
        "resolved_image" => "ghcr.io/acme/paid-agent@sha256:#{'a' * 64}",
        "digest" => "sha256:#{'a' * 64}",
        "architecture" => "amd64",
        "registry" => "ghcr.io",
        "repository" => "acme/paid-agent",
        "provenance_reference" => "base-amd64-2026-08-17"
      )
    end
  end

  describe "#clear_runtime_image_selection!" do
    it "removes the persisted runtime image metadata while leaving other external_metadata untouched" do
      agent_run = create(:agent_run)
      agent_run.record_runtime_image_selection!(
        "requested_image" => "paid-agent:latest",
        "resolved_image" => "ghcr.io/acme/paid-agent@sha256:#{'a' * 64}",
        "digest" => "sha256:#{'a' * 64}"
      )
      agent_run.update!(external_metadata: agent_run.external_metadata.merge("other_key" => { "kept" => true }))

      agent_run.clear_runtime_image_selection!

      expect(agent_run.reload.external_metadata).to eq("other_key" => { "kept" => true })
      expect(agent_run.runtime_image_selection).to be_nil
    end

    it "is a no-op when no runtime image selection is recorded" do
      agent_run = create(:agent_run)
      original_metadata = agent_run.external_metadata

      agent_run.clear_runtime_image_selection!

      expect(agent_run.reload.external_metadata).to eq(original_metadata)
    end
  end

  describe "#reconcile_stale_container!" do
    it "clears the recorded runtime image selection so a replacement container records a fresh resolution" do
      agent_run = create(:agent_run, container_id: "dead-container-id")
      agent_run.record_runtime_image_selection!(
        "requested_image" => "paid-agent:latest",
        "resolved_image" => "ghcr.io/acme/paid-agent@sha256:#{'a' * 64}",
        "digest" => "sha256:#{'a' * 64}"
      )
      agent_run.send(:reconcile_stale_container!, nil)

      expect(agent_run.reload.container_id).to be_nil
      expect(agent_run.runtime_image_selection).to be_nil
    end
  end

  describe "#provision_execution_environment" do
    # @spec CONTAINER-RUNTIME-016 IMMUTABLE-IMAGE-002
    it "replaces a dead runner environment without inheriting its image selection" do
      agent_run = create(:agent_run, container_id: "dead-container-id", container_host: "local")
      old_handle = ExecutionRunners::RunnerHandle.new(runner_type: :local_docker,
        identifier: "dead-container-id", host: "local", workspace_ref: "paid-workspace-#{agent_run.id}", metadata: {})
      new_handle = old_handle.with(identifier: "fresh-container-id")
      agent_run.update!(runner_handle: old_handle.to_storage)
      agent_run.record_runtime_image_selection!(
        "requested_image" => "paid-agent:latest",
        "resolved_image" => "ghcr.io/acme/paid-agent@sha256:#{'a' * 64}",
        "digest" => "sha256:#{'a' * 64}"
      )
      FeatureFlags.enable!(:execution_runner_enabled, project: agent_run.project)
      runner = instance_double(ExecutionRunners::LocalDockerRunner, running?: false, cleanup: true, provision: new_handle)
      allow(ExecutionRunners).to receive(:resolve_for).with(agent_run).and_return(runner)
      allow(Containers::PoolManager).to receive(:new).with(project: agent_run.project)
        .and_return(instance_double(Containers::PoolManager, acquire: nil))
      allow(PoolReplenishmentJob).to receive(:perform_later)

      expect(agent_run.provision_execution_environment).to be_success

      expect(runner).to have_received(:cleanup).with(handle: old_handle, force: true)
      expect(agent_run.reload).to have_attributes(container_id: "fresh-container-id", container_host: "local", runner_handle: new_handle.to_storage)
      expect(agent_run.runtime_image_selection).to include("resolved_image" => "paid-agent:latest", "digest" => nil)
    end
  end
end
