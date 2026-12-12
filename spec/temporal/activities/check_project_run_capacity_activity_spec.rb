# frozen_string_literal: true

require "rails_helper"

RSpec.describe Activities::CheckProjectRunCapacityActivity do
  let(:activity) { described_class.new }

  describe "#execute" do
    # @spec CONTAINER-RUNTIME-073
    it "retains the configured default host ceiling when placement is omitted" do
      project = create(:project)
      project.created_by.settings.update!(run_concurrency_mode: "manual",
        max_concurrent_runs: 10, max_parallel_agents_per_project: 10)
      create(:agent_run, :running, project: project, container_host: "local")
      allow(Containers.host_registry).to receive(:default_host).and_return("local")
      allow(Containers.host_registry).to receive(:host_limit_for).and_call_original
      allow(Containers.host_registry).to receive(:host_limit_for).with("local").and_return(1)

      result = activity.execute(project_id: project.id)

      expect(result).to include(has_capacity: false, selected_host: "local", reason: "host_hard_ceiling")
    end

    it "returns has_capacity: false when project is not found" do
      result = activity.execute({ project_id: -1 })

      expect(result[:has_capacity]).to be false
      expect(result[:available_slots]).to eq(0)
      expect(result[:error]).to eq("project_not_found")
    end

    it "returns has_capacity: false when project has no owner" do
      project = create(:project)
      allow(Project).to receive(:find_by).with(id: project.id).and_return(project)
      allow(project).to receive(:effective_owner).and_return(nil)

      result = activity.execute({ project_id: project.id })

      expect(result[:has_capacity]).to be false
      expect(result[:available_slots]).to eq(0)
      expect(result[:error]).to eq("owner_not_found")
    end

    it "returns available slots based on project-level limit" do
      project = create(:project)
      user = project.created_by
      user.settings.update!(max_parallel_agents_per_project: 3, max_concurrent_runs: 10)

      create(:agent_run, :running, project: project)

      result = activity.execute({ project_id: project.id })

      expect(result[:has_capacity]).to be true
      expect(result[:available_slots]).to eq(2)
      expect(result[:project_active_count]).to eq(1)
      expect(result[:max_parallel_per_project]).to eq(3)
    end

    # @spec CONTAINER-RUNTIME-073
    it "uses the supplied host for project parallelism" do
      project = create(:project)
      user = project.created_by
      user.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 1,
        max_parallel_agents_per_project: 1)
      create(:agent_run, :running, project: project, container_host: "local")

      result = activity.execute({ project_id: project.id, container_host: "remote" })

      expect(result).to include(has_capacity: true, available_slots: 1,
        project_active_count: 0, selected_host: "remote", hardware_scope: "host",
        tenant_user_scope: "cross_host")
    end

    it "returns has_capacity: false when project is at max parallel limit" do
      project = create(:project)
      user = project.created_by
      user.settings.update!(max_parallel_agents_per_project: 2, max_concurrent_runs: 10)

      create(:agent_run, :running, project: project)
      create(:agent_run, :running, project: project)

      result = activity.execute({ project_id: project.id })

      expect(result[:has_capacity]).to be false
      expect(result[:available_slots]).to eq(0)
    end

    it "respects user-level concurrent run limit" do
      project = create(:project)
      other_project = create(:project, created_by: project.created_by, account: project.account)
      user = project.created_by
      user.settings.update!(max_parallel_agents_per_project: 5, max_concurrent_runs: 2)

      create(:agent_run, :running, project: other_project)

      result = activity.execute({ project_id: project.id })

      expect(result[:has_capacity]).to be true
      # project has 5 slots, but user only has 1 remaining
      expect(result[:available_slots]).to eq(1)
    end

    it "does not count finished runs" do
      project = create(:project)
      user = project.created_by
      user.settings.update!(max_parallel_agents_per_project: 2, max_concurrent_runs: 10)

      create(:agent_run, :completed, project: project)
      create(:agent_run, :failed, project: project)

      result = activity.execute({ project_id: project.id })

      expect(result[:has_capacity]).to be true
      expect(result[:available_slots]).to eq(2)
    end

    it "does not expose removed PR aggregation state" do
      project = create(:project)

      result = activity.execute({ project_id: project.id })

      expect(result).not_to have_key(:pr_aggregation_enabled)
    end

    it "does not count unclaimed queued runs as active" do
      project = create(:project)
      user = project.created_by
      user.settings.update!(max_parallel_agents_per_project: 1, max_concurrent_runs: 10)

      create(:agent_run, :queued, project: project)

      result = activity.execute({ project_id: project.id })

      expect(result[:has_capacity]).to be true
      expect(result[:available_slots]).to eq(1)
    end

    it "counts claimed queued runs against capacity" do
      project = create(:project)
      user = project.created_by
      user.settings.update!(max_parallel_agents_per_project: 1, max_concurrent_runs: 10)

      create(:agent_run, :queued, project: project, temporal_workflow_id: "claimed")

      result = activity.execute({ project_id: project.id })

      expect(result[:has_capacity]).to be false
      expect(result[:available_slots]).to eq(0)
    end

    it "uses the shared auto admission result when run concurrency is auto" do
      project = create(:project)
      user = project.created_by
      user.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: nil, max_parallel_agents_per_project: 2)
      allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
        available: true,
        effective_agent_budget_bytes: 10 * 1024 * 1024 * 1024,
        snapshot_at: Time.current,
        confidence: "high",
        docker_memory_bytes: 16 * 1024 * 1024 * 1024
      )

      result = activity.execute({ project_id: project.id })

      expect(result[:has_capacity]).to be true
      expect(result[:available_slots]).to eq(2)
      expect(result[:max_concurrent_runs]).to eq(2)
    end
  end
end
