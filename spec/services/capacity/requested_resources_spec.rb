# frozen_string_literal: true

require "rails_helper"

RSpec.describe Capacity::RequestedResources do
  describe "malformed workload requests" do
    let(:project) { create(:project) }
    let(:owner) { project.effective_owner }

    # @spec CONTAINER-RUNTIME-027
    it "treats non-object requested resources as absent" do
      [ "large", 42, [ "large" ] ].each do |malformed|
        metadata = { "requested_resources" => malformed }
        run = create(:agent_run, project: project, external_metadata: metadata)

        expect(described_class.for_context(user: owner, project: project, external_metadata: metadata)).to eq(
          described_class.for_context(user: owner, project: project)
        )
        expect(described_class.for_agent_run(run)).to eq(described_class.for_context(user: owner, project: project))
        expect(described_class.workload_requested?(malformed)).to be(false)
      end
    end
  end

  describe "host memory defaults" do
    let(:project) { create(:project) }
    let(:owner) { project.effective_owner }
    let!(:host) { create(:docker_host, account: project.account, default_agent_memory_gib: 3) }
    let(:run) { create(:agent_run, project: project, container_host: nil, external_metadata: { "planned_container_host" => host.identifier }) }

    # @spec CONTAINER-RUNTIME-027
    it "uses the planned host default instead of the user default" do
      owner.settings.update!(container_memory_bytes: 4.gigabytes)
      expect(described_class.for_agent_run(run)[:memory_bytes]).to eq(3.gigabytes)
    end

    # @spec CONTAINER-RUNTIME-027
    it "evaluates each candidate without changing the queued request" do
      local = create(:docker_host, :local, account: project.account, default_agent_memory_gib: 4)
      remote = described_class.for_context(user: owner, project: project, container_host: host.identifier)
      expect(remote[:memory_bytes]).to eq(3.gigabytes)
      expect(described_class.for_context(user: owner, project: project, container_host: local.identifier)[:memory_bytes]).to eq(4.gigabytes)
    end

    # @spec CONTAINER-RUNTIME-027
    it "does not read another account's identically named host" do
      other = create(:project)
      other.effective_owner.settings.update!(container_memory_bytes: 6.gigabytes)
      request = described_class.for_context(user: other.effective_owner, project: other, container_host: host.identifier)
      expect(request[:memory_bytes]).to eq(6.gigabytes)
    end

    # @spec CONTAINER-RUNTIME-027
    it "preserves an explicit larger request and fills missing dimensions" do
      run.update!(external_metadata: run.external_metadata.merge("requested_resources" => { "memory_bytes" => 5.gigabytes }))
      request = described_class.for_agent_run(run)
      expect(request).to include(memory_bytes: 5.gigabytes, cpu_quota: 200_000, disk_bytes: described_class::DISK_BYTES_DEFAULT)
    end

    # @spec CONTAINER-RUNTIME-027
    it "preserves a recorded request when host defaults change" do
      snapshot = described_class.for_agent_run(run).stringify_keys.merge("workload_requested" => false)
      run.update!(external_metadata: run.external_metadata.merge("requested_resources" => snapshot))
      host.update!(default_agent_memory_gib: 4)
      expect(described_class.for_agent_run(run)[:memory_bytes]).to eq(3.gigabytes)
      expect(ExecutionRunners::RunSpec.from_agent_run(run).resources.memory_bytes).to eq(3.gigabytes)
    end

    # @spec CONTAINER-RUNTIME-027
    it "marks a resolved default snapshot as not explicitly requested" do
      snapshot = described_class.for_agent_run(run).stringify_keys.merge("workload_requested" => false)

      expect(snapshot).to include("workload_requested" => false)
      expect(described_class.workload_requested?(snapshot)).to be(false)
    end

    # @spec CONTAINER-RUNTIME-027
    it "uses named workload presets ahead of the host default" do
      run.update!(external_metadata: run.external_metadata.merge("requested_resources" => { "profile" => "large" }))
      expected = ExecutionRunners::ExecutionResources.profile("large").memory_bytes
      expect(described_class.for_agent_run(run)[:memory_bytes]).to eq(expected)
    end

    # @spec CONTAINER-RUNTIME-027
    it "does not apply new defaults to an older running run without a resource snapshot" do
      owner.settings.update!(container_memory_bytes: 4.gigabytes)
      run.update!(status: "running")
      expect(described_class.for_agent_run(run)[:memory_bytes]).to eq(4.gigabytes)
    end
  end

  describe ".for_agent_run" do
    def requested_resources_with_unknown_profile
      {
        "requested_resources" => {
          "profile" => "unknown",
          "cpu_quota" => 123_000,
          "memory_bytes" => 5.gigabytes,
          "disk_bytes" => 2.gigabytes
        }
      }
    end

    def unknown_profile_warning_for(run)
      hash_including(
        message: "capacity.requested_resources.unknown_profile",
        profile_name: "unknown",
        error: 'Unknown execution resource profile: "unknown"',
        agent_run_id: run.id
      )
    end

    # @spec CONTAINER-RUNTIME-027
    it "logs and falls back to explicit values when the requested profile is unknown" do
      project = create(:project)
      run = create(:agent_run, project: project, external_metadata: requested_resources_with_unknown_profile)

      allow(Rails.logger).to receive(:warn)

      expect(described_class.for_agent_run(run)).to eq(
        cpu_quota: 123_000,
        memory_bytes: 5.gigabytes,
        disk_bytes: 2.gigabytes,
        profile: nil
      )

      expect(Rails.logger).to have_received(:warn).with(unknown_profile_warning_for(run))
    end

    # @spec CONTAINER-RUNTIME-027
    # A typoed profile with no numeric overrides must not read as a free run:
    # unset dimensions fall back to the usual default request so admission and
    # accounting still count them against the ceilings.
    it "falls back to the default request when the profile is unknown and no numeric overrides are set" do
      project = create(:project)
      project.effective_owner.settings.update!(container_memory_bytes: 6.gigabytes)
      run = create(:agent_run, project: project, external_metadata: {
        "requested_resources" => { "profile" => "unknown" }
      })

      allow(Rails.logger).to receive(:warn)

      expect(described_class.for_agent_run(run)).to eq(
        cpu_quota: Containers::Provision::DEFAULTS[:cpu_quota],
        memory_bytes: 6.gigabytes,
        disk_bytes: described_class::DISK_BYTES_DEFAULT,
        profile: nil
      )

      expect(Rails.logger).to have_received(:warn).with(unknown_profile_warning_for(run))
    end

    # @spec CONTAINER-RUNTIME-027
    it "keeps partial numeric overrides and defaults only the unset dimensions" do
      project = create(:project)
      run = create(:agent_run, project: project, external_metadata: {
        "requested_resources" => {
          "profile" => "unknown",
          "memory_bytes" => 5.gigabytes
        }
      })

      allow(Rails.logger).to receive(:warn)

      expect(described_class.for_agent_run(run)).to eq(
        cpu_quota: Containers::Provision::DEFAULTS[:cpu_quota],
        memory_bytes: 5.gigabytes,
        disk_bytes: described_class::DISK_BYTES_DEFAULT,
        profile: nil
      )
    end
  end
end
