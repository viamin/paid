# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::BackendScheduler do
  let(:project) { create(:project) }
  let(:agent_run) { create(:agent_run, :queued, project: project) }
  let(:local_backend) { instance_double(Containers::Backends::LocalDocker, identifier: "local") }
  let(:elguapo_backend) { instance_double(Containers::Backends::RemoteDocker, identifier: "elguapo") }
  let(:aws_backend) { instance_double(Containers::Backends::RemoteDocker, identifier: "aws-runner-1") }
  let(:api_key_default_host) { nil }
  let(:registry) do
    Containers::HostRegistry::Registry.new(
      default_host: "local",
      api_key_default_host: api_key_default_host,
      fallback_policy: "first_healthy",
      hosts: [
        Containers::HostRegistry::HostDefinition.new(identifier: "local", backend: local_backend, max_concurrent_runs: 2, fallback_enabled: true),
        Containers::HostRegistry::HostDefinition.new(identifier: "elguapo", backend: elguapo_backend, max_concurrent_runs: 4, fallback_enabled: true),
        Containers::HostRegistry::HostDefinition.new(identifier: "aws-runner-1", backend: aws_backend, max_concurrent_runs: 8, fallback_enabled: true)
      ]
    )
  end

  def healthy_backend(identifier)
    instance_double(Containers::Backends::LocalDocker,
      identifier: identifier,
      ping: true)
  end

  def preferred_host_selection
    {
      "container_host_selection" => {
        "preferred_host" => "elguapo",
        "fallback" => "first_healthy"
      }
    }
  end

  def expect_cached_requirements_for(agent_run:, requested_resources:, provisioner:, requirements:)
    expect(Capacity::RequestedResources).to have_received(:for_agent_run).once.with(agent_run)
    expect(provisioner).to have_received(:service_declarations).once.with(agent_run)
    expect(ExecutionRunners::CapabilityRequirements).to have_received(:from_agent_run).once.with(
      agent_run,
      worktree_path: nil,
      service_declarations: [],
      requested_resources: requested_resources,
      architecture: "arm64"
    )
    expect(Containers::Provision).to have_received(:compatibility_for).exactly(3).times do |args|
      expect(args[:requirements]).to equal(requirements)
    end
  end

  before do
    # RDR-048 health-check contract: BackendScheduler calls ping on every
    # candidate backend (except explicitly-pinned hosts). Stub all backends
    # in the registry to return a healthy result so the existing fallback
    # semantics are exercised before health-specific tests run.
    allow(local_backend).to receive(:ping).and_return(true)
    allow(elguapo_backend).to receive(:ping).and_return(true)
    allow(aws_backend).to receive(:ping).and_return(true)
    allow(Containers::Provision).to receive(:compatibility_for)
      .and_return(Containers::Provision::CompatibilityResult.new(compatible: true, error_message: nil))
  end

  # @spec CONTAINER-RUNTIME-089
  it "preserves container ownership when no API default remains configured" do
    agent_run.update!(container_id: "existing-container", container_host: "elguapo")

    result = described_class.call(agent_run:, registry:)

    expect(result.selection_source).to eq("existing")
    expect(result.candidate_hosts).to eq([ "elguapo" ])
    expect(result.fallback_policy).to eq("disabled")
  end

  # @spec LLM-ROUTING-015
  it "keeps legacy container metadata from moving standalone text execution off its actual backend" do
    agent_run.update!(goal: "analyze_issue", container_id: "legacy-container", container_host: "elguapo")

    result = described_class.call(agent_run:, registry:)

    expect(result.requested_host).to eq("local")
    expect(result.candidate_hosts).to eq([ "local" ])
  end

  it "keeps explicit host selection pinned to that host" do
    agent_run.update!(external_metadata: { "container_host_selection" => { "explicit_host" => "elguapo" } })

    result = described_class.call(agent_run: agent_run, registry: registry)

    expect(result.selection_source).to eq("explicit")
    expect(result.candidate_hosts).to eq([ "elguapo" ])
  end

  # @spec CONTAINER-RUNTIME-089
  context "with an API-runner default host" do
    let(:api_key_default_host) { "elguapo" }
    let(:runner) do
      create(:runner, :api_key, user: project.created_by, runner_key: "opencode",
        provider_api_key: create(:provider_api_key, user: project.created_by, api_service_type: "openrouter"),
        config: { "opencode" => { "api_provider" => "openrouter", "model" => "openai/gpt-oss-20b" } })
    end
    let(:agent_run) { create(:agent_run, :queued, project: project, runner: runner) }

    # @spec LLM-ROUTING-015
    AgentRun::TEXT_ONLY_GOALS.each do |goal|
      it "admits #{goal} only on its actual default text backend" do
        agent_run.update!(goal: goal)
        result = described_class.call(agent_run: agent_run, registry: registry)
        expect(result.requested_host).to eq("local")
        expect(result.candidate_hosts).to eq([ "local" ])
      end
    end

    it "keeps enhancement on the API runner's ordinary host selection" do # @spec LLM-ROUTING-015
      agent_run.update!(goal: "enhance_issue")

      result = described_class.call(agent_run: agent_run, registry: registry)

      expect(result.requested_host).to eq("elguapo")
      expect(result.candidate_hosts).to include("elguapo")
    end

    it "honors an explicit remote enhancement host" do # @spec LLM-ROUTING-015
      agent_run.update!(goal: "enhance_issue", external_metadata: { container_host_selection: { explicit_host: "elguapo" } })

      result = described_class.call(agent_run: agent_run, registry: registry)

      expect(result.candidate_hosts).to eq([ "elguapo" ])
    end

    it "accepts a configured alias of the actual text backend" do # @spec LLM-ROUTING-015
      agent_run.update!(goal: "analyze_issue")
      alias_registry = Containers::HostRegistry::Registry.new(
        default_host: "text-alias", api_key_default_host: "elguapo", fallback_policy: "first_healthy",
        hosts: [
          Containers::HostRegistry::HostDefinition.new(identifier: "text-alias", backend: local_backend, max_concurrent_runs: 2, fallback_enabled: true),
          Containers::HostRegistry::HostDefinition.new(identifier: "elguapo", backend: elguapo_backend, max_concurrent_runs: 4, fallback_enabled: true)
        ])
      result = described_class.call(agent_run: agent_run, registry: alias_registry)
      expect(result.candidate_hosts).to eq([ "text-alias" ])
    end

    it "does not silently move an explicitly remote text request to local execution" do # @spec LLM-ROUTING-015
      agent_run.update!(goal: "analyze_issue", external_metadata: { container_host_selection: { explicit_host: "elguapo" } })
      result = described_class.call(agent_run: agent_run, registry: registry)
      expect(result.candidate_hosts).to be_empty
      expect(result.compatibility_failures["elguapo"]).to include("default backend local")
    end

    context "with only an account-level API default" do
      let(:api_key_default_host) { nil }

      before do
        create(:docker_host, account: project.account, identifier: "elguapo")
        project.account.tenant_setting!.update_column(:api_runner_docker_host_identifier, "elguapo")
      end

      # @spec LLM-ROUTING-015 @spec CONTAINER-RUNTIME-089
      AgentRun::TEXT_ONLY_GOALS.each do |goal|
        it "keeps #{goal} on the actual text backend despite the account API preference" do
          agent_run.update!(goal: goal)

          result = described_class.call(agent_run: agent_run, registry: registry)

          expect(result.requested_host).to eq("local")
          expect(result.candidate_hosts).to eq([ "local" ])
        end
      end

      # @spec LLM-ROUTING-015 @spec CONTAINER-RUNTIME-089
      it "uses the account API preference for enhancement" do
        agent_run.update!(goal: "enhance_issue")

        result = described_class.call(agent_run: agent_run, registry: registry)

        expect(result.requested_host).to eq("elguapo")
      end
    end

    it "uses API authentication rather than the provider name for default placement" do
      result = described_class.call(agent_run: agent_run, registry: registry)

      expect(result.requested_host).to eq("elguapo")
      expect(result.candidate_hosts.first).to eq("elguapo")
    end

    # @spec CONTAINER-RUNTIME-089
    it "disables host fallback for tentative API coding placement without persisting a selection" do
      original_metadata = agent_run.external_metadata.deep_dup

      result = described_class.call(agent_run:, registry:)

      expect(result.candidate_hosts).to eq([ "elguapo" ])
      expect(result.fallback_policy).to eq("disabled")
      expect(agent_run.reload.external_metadata).to eq(original_metadata)
      expect(agent_run).not_to be_selected_runner_only
    end

    it "preserves an explicit local selection" do
      agent_run.update!(external_metadata: { "container_host_selection" => { "explicit_host" => "local" } })

      expect(described_class.call(agent_run: agent_run, registry: registry).candidate_hosts).to eq([ "local" ])
    end

    # @spec CONTAINER-RUNTIME-089
    it "prefers account configuration over the deployment API default" do
      create(:docker_host, account: project.account, identifier: "aws-runner-1")
      project.account.tenant_setting!.update_column(:api_runner_docker_host_identifier, "aws-runner-1")

      result = described_class.call(agent_run: agent_run, registry: registry)

      expect(result.requested_host).to eq("aws-runner-1")
    end

    it "keeps subscription runners on the shared default" do
      subscription = create(:runner, user: project.created_by, runner_key: "claude", auth_type: "subscription")
      agent_run.update!(runner: subscription, agent_type: "claude_code")

      expect(described_class.call(agent_run: agent_run, registry: registry).requested_host).to eq("local")
    end

    it "preserves existing container ownership without host fallback" do
      agent_run.update!(container_id: "existing-container", container_host: "local")

      result = described_class.call(agent_run: agent_run, registry: registry)

      expect(result.selection_source).to eq("existing")
      expect(result.candidate_hosts).to eq([ "local" ])
    end
  end

  it "falls back to the next compatible host for preferred host placement" do
    agent_run.update!(external_metadata: preferred_host_selection)
    allow(Containers::Provision).to receive(:compatibility_for)
      .with(hash_including(agent_run: agent_run, backend: elguapo_backend, worktree_path: nil))
      .and_return(Containers::Provision::CompatibilityResult.new(compatible: false, error_message: "elguapo unavailable"))

    result = described_class.call(agent_run: agent_run, registry: registry)

    expect(result.selection_source).to eq("preferred")
    expect(result.candidate_hosts).to eq([ "local", "aws-runner-1" ])
    expect(result.compatibility_failures).to include("elguapo" => "elguapo unavailable")
  end

  it "drops an unhealthy preferred host and falls back to a healthy alternative" do
    agent_run.update!(external_metadata: preferred_host_selection)
    allow(elguapo_backend).to receive(:ping).and_raise(Docker::Error::DockerError, "connection refused")

    result = described_class.call(agent_run: agent_run, registry: registry)

    expect(result.selection_source).to eq("preferred")
    expect(result.candidate_hosts).to eq([ "local", "aws-runner-1" ])
    expect(result.health_failures.keys).to include("elguapo")
  end

  it "does not call ping for explicitly-pinned hosts" do
    agent_run.update!(external_metadata: { "container_host_selection" => { "explicit_host" => "elguapo" } })

    result = described_class.call(agent_run: agent_run, registry: registry)

    expect(result.candidate_hosts).to eq([ "elguapo" ])
    expect(elguapo_backend).not_to have_received(:ping)
  end

  # @spec EXEC-DISABLE-004
  it "excludes a candidate host that has an active backend-scoped execution control" do
    docker_host = create(:docker_host, account: project.account, identifier: "elguapo")
    create(:execution_control, :backend_scope, :enabled, docker_host: docker_host)
    agent_run.update!(external_metadata: preferred_host_selection)

    result = described_class.call(agent_run: agent_run, registry: registry)

    expect(result.selection_source).to eq("preferred")
    expect(result.candidate_hosts).to eq([ "local", "aws-runner-1" ])
    expect(result.compatibility_failures).to include("elguapo" => "Host elguapo is disabled by an execution control")
  end

  it "returns an empty candidate list when no host is configured or healthy" do
    agent_run.update!(external_metadata: preferred_host_selection)
    allow(local_backend).to receive(:ping).and_raise(Docker::Error::DockerError, "local down")
    allow(aws_backend).to receive(:ping).and_raise(Docker::Error::DockerError, "aws down")
    allow(elguapo_backend).to receive(:ping).and_raise(Docker::Error::DockerError, "elguapo down")

    result = described_class.call(agent_run: agent_run, registry: registry)

    expect(result.candidate_hosts).to eq([])
    expect(result.health_failures.keys).to contain_exactly("elguapo", "local", "aws-runner-1")
  end

  # @spec CONTAINER-RUNTIME-043
  # @spec IMMUTABLE-IMAGE-001
  it "surfaces runtime image selection errors as run-intrinsic scheduler failures" do
    agent_run.update!(external_metadata: preferred_host_selection)
    allow(ExecutionRunners::RunSpec).to receive(:resolve_architecture)
      .with(agent_run)
      .and_raise(Containers::RuntimeImageCatalog::InactiveImageError, "Runtime image reference \"retired\" is deprecated")

    result = described_class.call(agent_run: agent_run, registry: registry)

    expect(result.candidate_hosts).to eq([])
    expect(result.requirements_error).to eq("Runtime image reference \"retired\" is deprecated")
    expect(result.compatibility_failures).to eq({})
    expect(Containers::Provision).not_to have_received(:compatibility_for)
  end

  # @spec CONTAINER-RUNTIME-043
  it "derives capability requirements once per scheduling pass and reuses them for every candidate host" do
    agent_run.update!(external_metadata: preferred_host_selection)
    requested_resources = Capacity::RequestedResources.for_agent_run(agent_run)
    requirements = ExecutionRunners::CapabilityRequirements.new(capabilities: [ :streaming_logs ])
    provisioner = instance_double(Containers::ServiceProvisioner, service_declarations: [])

    allow(Containers::ServiceProvisioner).to receive(:new).and_return(provisioner)
    allow(Capacity::RequestedResources).to receive(:for_agent_run).and_return(requested_resources)
    allow(ExecutionRunners::RunSpec).to receive(:resolve_architecture).with(agent_run).and_return("arm64")
    allow(ExecutionRunners::CapabilityRequirements).to receive(:from_agent_run)
      .and_return(requirements)

    described_class.call(agent_run: agent_run, registry: registry)

    expect_cached_requirements_for(
      agent_run: agent_run,
      requested_resources: requested_resources,
      provisioner: provisioner,
      requirements: requirements
    )
  end
end
