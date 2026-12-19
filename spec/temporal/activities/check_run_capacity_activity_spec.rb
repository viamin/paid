# frozen_string_literal: true

require "rails_helper"

RSpec.describe Activities::CheckRunCapacityActivity do
  let(:activity) { described_class.new }
  let(:project) { create(:project) }

  describe "#execute" do
    # @spec CONTAINER-RUNTIME-073
    it "retains the configured default host ceiling when placement is omitted" do
      project.created_by.settings.update!(run_concurrency_mode: "manual",
        max_concurrent_runs: 10, max_parallel_agents_per_project: 10)
      create(:agent_run, :running, project: project, container_host: "local")
      allow(Containers.host_registry).to receive(:default_host).and_return("local")
      allow(Containers.host_registry).to receive(:host_limit_for).and_call_original
      allow(Containers.host_registry).to receive(:host_limit_for).with("local").and_return(1)

      result = activity.execute(project_id: project.id)

      expect(result).to include(has_capacity: false, selected_host: "local", reason: "host_hard_ceiling")
    end

    it "returns has_capacity: false without a project context (fail closed)" do
      result = activity.execute({})

      expect(result[:has_capacity]).to be false
      expect(result[:user_active_count]).to be_nil
      expect(result[:max_concurrent_runs]).to be_nil
    end

    # @spec CONTAINER-RUNTIME-073 CONTAINER-RUNTIME-075
    it "selects an eligible fallback when the preferred host has no hardware capacity" do
      project.created_by.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 1)
      create(:agent_run, :running, project: project, container_host: "preferred")

      result = activity.execute(project_id: project.id, container_hosts: %w[preferred remote])

      expect(result).to include(has_capacity: true, selected_host: "remote")
    end

    # @spec CONTAINER-RUNTIME-073 CONTAINER-RUNTIME-075
    it "returns the final denial when every candidate host is at capacity" do
      project.created_by.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 1)
      create(:agent_run, :running, project: project, container_host: "preferred")
      create(:agent_run, :running, project: project, container_host: "remote")

      result = activity.execute(project_id: project.id, container_hosts: %w[preferred remote])

      expect(result).to include(
        has_capacity: false,
        selected_host: "remote",
        reason: "user_hard_ceiling"
      )
    end

    # @spec CONTAINER-RUNTIME-074 CONTAINER-RUNTIME-075
    it "does not try another host after a cross-host policy denial" do
      project.created_by.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 2)
      project.account.tenant_setting!.update!(max_concurrent_create_pr_runs: 1)
      create(:agent_run, :running, project: project, goal: "create_pr", container_host: "remote")

      result = activity.execute(project_id: project.id, goal: "create_pr", container_hosts: %w[preferred remote])

      expect(result).to include(
        has_capacity: false,
        selected_host: "preferred",
        reason: "create_pr_hard_ceiling"
      )
    end

    it "fails closed when capacity-aware placement has no eligible hosts" do
      result = activity.execute(project_id: project.id, container_hosts: [])

      expect(result).to include(
        has_capacity: false,
        selected_host: nil,
        reason: "no_eligible_container_host"
      )
    end

    it "does not count queued runs as active" do
      project = create(:project)
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 1)
      create(:agent_run, :queued, project: project)

      result = activity.execute({ project_id: project.id })

      expect(result[:has_capacity]).to be true
      expect(result[:user_active_count]).to eq(0)
    end

    it "does not count finished runs as active" do
      project = create(:project)
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 1)
      create(:agent_run, :completed, project: project)
      create(:agent_run, :failed, project: project)

      result = activity.execute({ project_id: project.id })

      expect(result[:has_capacity]).to be true
      expect(result[:user_active_count]).to eq(0)
    end

    context "with project_id providing user context" do
      # @spec CONTAINER-RUNTIME-073
      it "checks the supplied host instead of charging remote capacity to local work" do
        project = create(:project)
        user = project.created_by
        user.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 1,
          max_parallel_agents_per_project: 1)
        create(:agent_run, :running, project: project, container_host: "local")

        result = activity.execute({ project_id: project.id, container_host: "remote" })

        expect(result).to include(has_capacity: true, selected_host: "remote",
          hardware_scope: "host", tenant_user_scope: "cross_host")
      end

      it "returns false when user reaches their max" do
        project = create(:project)
        user = project.created_by
        user.settings.update!(max_concurrent_runs: 1)
        create(:agent_run, :running, project: project)

        result = activity.execute({ project_id: project.id })

        expect(result[:has_capacity]).to be false
        expect(result[:max_concurrent_runs]).to eq(1)
      end

      it "returns true when user is below their max" do
        project = create(:project)
        user = project.created_by
        user.settings.update!(max_concurrent_runs: 5)
        # Runs from other users don't affect this user
        create(:agent_run, :running)
        create(:agent_run, :running)

        result = activity.execute({ project_id: project.id })

        expect(result[:has_capacity]).to be true
      end

      it "uses Docker-backed auto admission in auto mode" do
        project = create(:project)
        user = project.created_by
        user.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: nil)
        allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
          available: true,
          effective_agent_budget_bytes: 2 * 1024 * 1024 * 1024,
          snapshot_at: Time.current,
          confidence: "high",
          docker_memory_bytes: 8 * 1024 * 1024 * 1024
        )

        result = activity.execute({ project_id: project.id })

        expect(result[:has_capacity]).to be false
        expect(result[:reason]).to eq("insufficient_docker_capacity")
      end
    end
  end
end
