# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProcessRunQueueJob do
  let(:temporal_client) { double("TemporalClient") } # rubocop:disable RSpec/VerifiedDoubles
  let(:workflow_handle) { double("WorkflowHandle", id: "queued-workflow-id") } # rubocop:disable RSpec/VerifiedDoubles
  let(:job) { described_class.new }
  let(:auto_mode_snapshot) do
    {
      available: true,
      effective_agent_budget_bytes: 2 * 1024 * 1024 * 1024,
      snapshot_at: Time.current,
      confidence: "high",
      docker_memory_bytes: 8 * 1024 * 1024 * 1024
    }
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("PAID_DOCKER_BACKING_STORE_PROBE_PATH").and_return(nil)
    allow(Paid).to receive_messages(temporal_client: temporal_client, agent_task_queue: "paid-agent-tasks")
    allow(temporal_client).to receive(:start_workflow).and_return(workflow_handle)
  end

  it "parks repeated capacity denials for explicit resumption without spending runner retries" do # @spec AGENT-RETRY-020
    run = create(:agent_run, :queued, :automatic, stale_requeue_count: 1)
    5.times do
      job.send(:park_run_for_capacity, run, 1.minute.from_now, "project_provisioning_rate_limit")
      run.reload
      next if run.paused?

      run.update_columns(rate_limited_until: 1.minute.ago)
      StaleRunDetectorJob.new.send(:recover_rate_limited_run, run)
    end
    expect(run.reload).to be_paused
    expect(run.stale_requeue_count).to eq(1)
    expect(Notification.active.blocking.exists?(subject: run)).to be true
    run.update_columns(paused_at: 2.days.ago)
    expect(StaleRunDetectorJob.new.send(:stale_paused_runs, 1.day.ago)).not_to include(run)
    expect(StaleRunDetectorJob.new.send(:requeue_stale_paused_run, run)).to eq(:skip)
    expect(run.resume!).to be true
    expect(run.reload).to be_queued
    expect(Notification.active.blocking.exists?(subject: run)).to be false
  end

  describe "post-start provisioning bookkeeping" do
    # @spec CONTAINER-RUNTIME-027
    it "records the admitted resources before dispatch even if the host default changes" do
      run = create(:agent_run, :with_default_runner, :queued)
      host = create(:docker_host, account: run.project.account, default_agent_memory_gib: 3)
      request = { cpu_quota: 200_000, memory_bytes: 3.gigabytes, disk_bytes: 2.gigabytes }
      host.update!(default_agent_memory_gib: 4)
      allow(temporal_client).to receive(:start_workflow) do
        expect(run.reload.external_metadata["requested_resources"]).to eq(
          request.stringify_keys.merge("workload_requested" => false)
        )
        expect(run.provisioning_started_at).to be_nil
        workflow_handle
      end

      job.send(:start_claimed_run, run, planned_container_host: host.identifier, requested_resources: request)
      expect(Capacity::RequestedResources.for_agent_run(run.reload)[:memory_bytes]).to eq(3.gigabytes)
    end

    # @spec RUNNER-FALLBACK-016
    it "fails a missing selected-only runner before admission or rebinding" do
      run = create(:agent_run, :with_default_runner)
      runner = run.project.effective_owner.runners.find_by!(runner_key: "claude")
      run.update!(runner: runner, external_metadata: { "runner_selection_mode" => "selected_only" })
      run.update_column(:runner_id, nil)

      expect(AgentRuns::BindRunner).not_to receive(:call)
      job.perform

      expect(run.reload.status).to eq("failed")
      expect(run.error_message).to include("selected runner")
    end

    # @spec RUNNER-FALLBACK-016
    it "does not rebind a selected-only run when its runner is unavailable" do
      run = create(:agent_run, :with_default_runner)
      selected_runner = create(:runner, user: run.project.effective_owner, runner_key: "codex")
      run.update!(runner: selected_runner, external_metadata: { "runner_selection_mode" => "selected_only" })
      skipped = Set.new

      expect(AgentRuns::BindRunner).not_to receive(:call)
      job.send(:reroute_unavailable_runner, run, [ selected_runner.id ], skipped, {})

      expect(run.reload.runner_id).to eq(selected_runner.id)
      expect(skipped).to include(run.id)
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    it "preserves a resume claim written after the scheduler loaded the run" do
      run = create(:agent_run, :with_default_runner, :running, external_metadata: { "existing" => "retained" })
      scheduler_run = AgentRun.find(run.id)
      run.update!(external_metadata: run.external_metadata.merge(
        "queued_run_resume" => { "attempt" => 2 }, "activity_evidence" => "retained"
      ))

      job.send(:record_provisioning_start!, scheduler_run, "local")

      expect(run.reload.external_metadata).to include(
        "existing" => "retained", "queued_run_resume" => { "attempt" => 2 },
        "activity_evidence" => "retained", "provisioning_started_at" => be_present
      )
      expect do
        Activities::CreateAgentRunActivity.new.send(:ensure_queued_resume_attempt_current!, run, 2)
      end.not_to raise_error
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    it "preserves a newer terminal result while recording accepted provisioning" do
      run = create(:agent_run, :with_default_runner, :running)
      scheduler_run = AgentRun.find(run.id)
      completed_at = Time.current.change(usec: 0)
      run.update!(status: "failed", completed_at: completed_at,
        external_metadata: run.external_metadata.merge("terminal_evidence" => "retained"))

      job.send(:record_provisioning_start!, scheduler_run, "local")

      expect(run.reload).to have_attributes(status: "failed", completed_at: completed_at)
      expect(run.external_metadata).to include("terminal_evidence" => "retained")
      expect do
        Activities::CreateAgentRunActivity.new.send(:ensure_queued_resume_attempt_current!, run, 1)
      end.to raise_error(Temporalio::Error::ApplicationError, "Queued run resume attempt is no longer current")
    end
  end

  # @spec PARTIAL-CLOSEOUT-067
  describe "native validation in the main queue" do
    let(:project) { create(:project, :with_default_runner) }
    let(:issue) { create(:issue, project:) }
    let(:native_run) do
      create(:agent_run, :with_default_runner, project:, issue:, initiating_user: project.effective_owner,
        agent_type: "internal_agent", goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL,
        synthetic: true, trigger_type: "manual", base_commit_sha: "a" * 40,
        external_metadata: { TechnicalPrerequisites::RECIPE_KEY => {
          "source_kind" => "project_revision", "source_run_id" => nil,
          "command" => "true", "commit_sha" => "a" * 40
        } })
    end

    before do
      project.effective_owner.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 1)
      stub_const("ProcessRunQueueJob::MAX_STARTS_PER_PERFORM", 1)
      allow(Containers::BackendScheduler).to receive(:call).and_return(
        Containers::BackendScheduler::Result.new(candidate_hosts: [ "local" ],
          fallback_policy: "disabled", selection_source: "default", requested_host: "local",
          compatibility_failures: {}, health_failures: {}))
      allow(Capacity::RunAdmission).to receive(:preview).and_return(
        allowed: true, mode: "manual", estimated_memory_per_run_bytes: 1.gigabyte)
      allow(Capacity::InfrastructureSpendGuard).to receive(:call).and_return(allowed: true)
    end

    it "ranks a manual native request ahead of automatic coding through the shared queue" do
      ordinary = create(:agent_run, :with_default_runner, project:, trigger_type: "automatic", created_at: 1.hour.ago)
      native_run

      expect(AgentRun.peek_next_queued_run&.id).to eq(native_run.id)
      expect(AgentRun.unclaimed_with_priority.pluck(:id)).to include(ordinary.id, native_run.id)
    end

    it "includes merged native checks but excludes preview and live-observation operations" do
      merged = create(:agent_run, :with_default_runner, project:, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL,
        synthetic: true, agent_type: "internal_agent", base_commit_sha: "b" * 40)
      live = create(:agent_run, :with_default_runner, project:, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL,
        synthetic: true, agent_type: "internal_agent", closeout_target_revision: "c" * 40)
      preview = create(:agent_run, :with_default_runner, project:, synthetic: true)
      invalid_role = create(:agent_run, :with_default_runner, project:, goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, synthetic: false)

      candidates = AgentRun.unclaimed_with_priority.pluck(:id)
      expect(candidates).to include(merged.id)
      expect(candidates).not_to include(live.id, preview.id, invalid_role.id)
    end

    it "reserves the admitted host and hands native work off without a runner or agent workflow" do
      native_run
      expect(AgentRuns::BindRunner).not_to receive(:call)
      expect(temporal_client).not_to receive(:start_workflow)

      expect { job.perform }
        .to have_enqueued_job(TechnicalPrerequisiteValidationJob).with(native_run.id, kind_of(String))

      expect(native_run.reload).to have_attributes(status: "running", started_at: nil,
        temporal_workflow_id: nil, container_host: nil)
      expect(native_run.external_metadata["planned_container_host"]).to eq("local")
      expect(AgentRun.active_count_for_project(project)).to eq(1)
    end

    it "keeps the same native request queued when shared capacity denies it" do
      native_run
      inputs = native_run.external_metadata.deep_dup
      allow(Capacity::RunAdmission).to receive(:preview).and_return(allowed: false, reason: "project_hard_ceiling")

      expect { job.perform }.not_to have_enqueued_job(TechnicalPrerequisiteValidationJob)

      expect(native_run.reload).to have_attributes(status: "queued", started_at: nil)
      expect(native_run.external_metadata.fetch(TechnicalPrerequisites::RECIPE_KEY)).to eq(inputs.fetch(TechnicalPrerequisites::RECIPE_KEY))
      expect(native_run.external_metadata.dig("technical_prerequisite_capacity", "reason")).to eq("project_hard_ceiling")
    end

    it "releases a failed handoff without failing or replacing the native request" do
      native_run
      allow(TechnicalPrerequisiteValidationJob).to receive(:perform_later).and_raise(ActiveJob::EnqueueError, "fixture handoff failure")

      expect { job.perform }.not_to change(AgentRun, :count)

      expect(native_run.reload).to have_attributes(status: "queued", started_at: nil, provisioning_started_at: nil)
      expect(native_run.external_metadata.dig("technical_prerequisite_capacity", "reason")).to eq("native_job_handoff_failed")
      expect(native_run.external_metadata).not_to have_key(TechnicalPrerequisites::ExecutionAdmission::DISPATCH_KEY)
    end
  end

  def temporal_priority_for(run)
    job.send(:temporal_priority_for, run)
  end

  def confidence_delivery_mapping(scope_revision:)
    {
      "coverage" => "complete",
      "scope_revision" => scope_revision,
      "prerequisites" => [
        { "id" => "intent", "assessment" => { "status" => "completed", "evidence_revision" => "evidence-#{scope_revision}", "intent_score" => 80, "technical_score" => 80 } }
      ],
      "design_artifacts" => [ { "path" => "docs/intent/example.md", "required" => true, "merged" => true, "scope_revision" => scope_revision, "revision" => "a" * 40 } ]
    }
  end

  def confidence_delivery_snapshot(project:, mapping:)
    FeatureIntents::ScopedReadiness.call(project:, mapping:).snapshot
  end

  def create_project_with_managed_claude(*traits, **attributes)
    create(:project, :with_default_runner, *traits, **attributes).tap do |project|
      create(:runner_credential, account: project.account, created_by: project.created_by,
        runner_key: "claude", token: file_fixture("claude_credentials_valid.json").read)
    end
  end

  def create_strict_priority_vs_fair_share_runs
    strict_account = create(:account)
    strict_account.tenant_setting!.update!(queue_fairness_mode: "strict_priority")
    strict_user = create(:user, account: strict_account)
    strict_user.settings.update!(max_concurrent_runs: 1)
    busy_project = create_project_with_managed_claude(account: strict_account, created_by: strict_user)

    fair_account = create(:account)
    fair_account.tenant_setting!.update!(queue_fairness_mode: "fair_share")
    fair_user = create(:user, account: fair_account)
    fair_user.settings.update!(max_concurrent_runs: 1)
    idle_project = create_project_with_managed_claude(account: fair_account, created_by: fair_user)

    strict_issue_a = create(:issue, project: busy_project, labels: [ "P1" ])
    strict_issue_b = create(:issue, project: busy_project, labels: [ "P1" ])
    strict_issue_c = create(:issue, project: busy_project, labels: [ "P1" ])
    create(:agent_run, :with_default_runner, :running, project: busy_project, trigger_type: "automatic", issue: strict_issue_a)
    create(:agent_run, :with_default_runner, :running, project: busy_project, trigger_type: "automatic", issue: strict_issue_b)
    strict_run = create(:agent_run, :with_default_runner, :queued, project: busy_project, trigger_type: "automatic",
      issue: strict_issue_c, created_at: 2.minutes.ago)

    fair_issue = create(:issue, project: idle_project, labels: [ "P2" ])
    fair_run = create(:agent_run, :with_default_runner, :queued, project: idle_project, trigger_type: "automatic",
      issue: fair_issue, created_at: 1.minute.ago)

    [ strict_run, fair_run ]
  end

  def create_strict_priority_vs_strict_priority_runs
    first_account = create(:account)
    first_account.tenant_setting!.update!(queue_fairness_mode: "strict_priority")
    first_user = create(:user, account: first_account)
    first_user.settings.update!(max_concurrent_runs: 1)
    busy_project = create_project_with_managed_claude(account: first_account, created_by: first_user)

    second_account = create(:account)
    second_account.tenant_setting!.update!(queue_fairness_mode: "strict_priority")
    second_user = create(:user, account: second_account)
    second_user.settings.update!(max_concurrent_runs: 1)
    idle_project = create_project_with_managed_claude(account: second_account, created_by: second_user)

    first_issue_a = create(:issue, project: busy_project, labels: [ "P1" ])
    first_issue_b = create(:issue, project: busy_project, labels: [ "P1" ])
    first_issue_c = create(:issue, project: busy_project, labels: [ "P1" ])
    create(:agent_run, :with_default_runner, :running, project: busy_project, trigger_type: "automatic", issue: first_issue_a)
    create(:agent_run, :with_default_runner, :running, project: busy_project, trigger_type: "automatic", issue: first_issue_b)
    first_run = create(:agent_run, :with_default_runner, :queued, project: busy_project, trigger_type: "automatic",
      issue: first_issue_c, created_at: 2.minutes.ago)

    second_issue = create(:issue, project: idle_project, labels: [ "P2" ])
    second_run = create(:agent_run, :with_default_runner, :queued, project: idle_project, trigger_type: "automatic",
      issue: second_issue, created_at: 1.minute.ago)

    [ first_run, second_run ]
  end

  def build_host_registry(fallback_policy: "first_healthy", api_key_default_host: nil)
    local_backend = instance_double(Containers::Backends::LocalDocker, identifier: "local", all_host_identifiers: [ "local" ], remote?: false, ping: true,
      backing_storage_observation: { reason: "backing_storage_probe_unconfigured" })
    elguapo_backend = instance_double(Containers::Backends::RemoteDocker, identifier: "elguapo", all_host_identifiers: [ "elguapo" ], remote?: true, ping: true,
      backing_storage_observation: { reason: "backing_storage_unsupported" })
    aws_backend = instance_double(Containers::Backends::RemoteDocker, identifier: "aws-runner-1", all_host_identifiers: [ "aws-runner-1" ], remote?: true, ping: true,
      backing_storage_observation: { reason: "backing_storage_unsupported" })
    registry = Containers::HostRegistry::Registry.new(
      default_host: "local",
      api_key_default_host: api_key_default_host,
      fallback_policy: fallback_policy,
      hosts: [
        Containers::HostRegistry::HostDefinition.new(identifier: "local", backend: local_backend, max_concurrent_runs: 2, fallback_enabled: true),
        Containers::HostRegistry::HostDefinition.new(identifier: "elguapo", backend: elguapo_backend, max_concurrent_runs: 4, fallback_enabled: true),
        Containers::HostRegistry::HostDefinition.new(identifier: "aws-runner-1", backend: aws_backend, max_concurrent_runs: 8, fallback_enabled: true)
      ]
    )

    { registry: registry, local_backend: local_backend, elguapo_backend: elguapo_backend, aws_backend: aws_backend }
  end

  def stub_multi_host_registry(registry_bundle)
    allow(Containers).to receive_messages(
      host_registry: registry_bundle.fetch(:registry),
      backend: registry_bundle.fetch(:local_backend)
    )
    allow(Containers).to receive(:backend_for).with("local").and_return(registry_bundle.fetch(:local_backend))
    allow(Containers).to receive(:backend_for).with("elguapo").and_return(registry_bundle.fetch(:elguapo_backend))
    allow(Containers).to receive(:backend_for).with("aws-runner-1").and_return(registry_bundle.fetch(:aws_backend))
    allow(Containers::Provision).to receive(:compatibility_for)
      .and_return(Containers::Provision::CompatibilityResult.new(compatible: true, error_message: nil))
  end

  def create_host_saturation_runs(host_counts)
    other_account = create(:account)
    other_user = create(:user, account: other_account)
    other_project = nil

    # @spec TEST-SUITE-017
    # Host occupancy needs distinct runs/issues, not a new project per host slot.
    host_counts.each do |host, count|
      count.times do
        other_project ||= create(:project, :with_default_runner, account: other_account, created_by: other_user)
        create(:agent_run, :with_default_runner, :running, project: other_project, container_host: host)
      end
    end
  end

  def create_host_selected_run(project:, host:, created_at:)
    create(:agent_run, :with_default_runner, :queued, project: project, created_at: created_at, external_metadata: {
      "container_host_selection" => {
        "explicit_host" => host
      }
    })
  end

  def create_preferred_host_run(project:, host: "elguapo", fallback: "first_healthy")
    create(:agent_run, :with_default_runner, :queued, project: project, external_metadata: {
      "container_host_selection" => {
        "preferred_host" => host,
        "fallback" => fallback
      }
    })
  end

  def expect_host_selected_log(run_id:, requested_host:, selected_host:, selection_source:, selection_reason:, fallback_policy:, fallback_chain:)
    expect(Rails.logger).to have_received(:info).with(
      hash_including(
        message: "process_run_queue.host_selected",
        agent_run_id: run_id,
        requested_host: requested_host,
        selected_host: selected_host,
        selection_source: selection_source,
        selection_reason: selection_reason,
        fallback_policy: fallback_policy,
        fallback_chain: fallback_chain
      )
    )
  end

  def expect_host_unavailable_log(run_id:, requested_host:, fallback_chain:, compatibility_failures:, health_failures:)
    expect(Rails.logger).to have_received(:info).with(
      hash_including(
        message: "process_run_queue.host_unavailable",
        agent_run_id: run_id,
        requested_host: requested_host,
        fallback_chain: fallback_chain,
        compatibility_failures: compatibility_failures,
        health_failures: health_failures
      )
    )
  end

  def retired_runtime_image_error
    "Runtime image reference \"retired\" is deprecated"
  end

  def expect_runtime_image_selection_skip(poisoned_run:, eligible_run:, started_ids:)
    expect(poisoned_run.reload).to have_attributes(
      status: "failed",
      error_message: retired_runtime_image_error,
      temporal_workflow_id: nil
    )
    expect(eligible_run.reload.temporal_workflow_id).to be_present
    expect(started_ids).to include(eligible_run.id)
    expect(Rails.logger).not_to have_received(:info).with(
      hash_including(message: "process_run_queue.host_unavailable", agent_run_id: poisoned_run.id)
    )
  end

  def expect_runner_spend_skip_log(reason:)
    expect(Rails.logger).to have_received(:info).with(hash_including(
      message: "process_run_queue.runner_spend_skip",
      reason: reason
    ))
  end

  def stub_capacity_aware_preferred_run(project:)
    user = project.created_by
    user.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: 20, max_parallel_agents_per_project: 20)
    stub_multi_host_registry(build_host_registry(fallback_policy: "capacity_aware"))
    stub_policy_decision(local_auto_decision)
    create_preferred_host_run(project: project, fallback: "capacity_aware")
  end

  def stub_host_capacity_snapshots(elguapo:, local:, aws:)
    snapshots = {
      "elguapo" => elguapo,
      "local" => local,
      "aws-runner-1" => aws
    }

    allow(Capacity::DockerSnapshot).to receive(:fetch) do |backend:|
      snapshots.fetch(backend.identifier).merge(
        backend_identifier: backend.identifier,
        docker_memory_bytes: 16.gigabytes
      )
    end
  end

  def stub_policy_limited_remote_memory
    remote_snapshot = capacity_policy_snapshot(identifier: "elguapo", kind: "remote", shared: true)
    exhausted_local_snapshot = remote_snapshot.dup.tap do |snapshot|
      snapshot.backend_identifier = "local"
      snapshot.backend_kind = "local"
      snapshot.backend_shared = false
      snapshot.available_memory_bytes = 0
    end
    allow(Capacity::DockerSnapshot).to receive(:call) do |backend:|
      backend.identifier == "local" ? exhausted_local_snapshot : remote_snapshot
    end
    allow(Capacity::Policy).to receive(:call).and_call_original
    allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
      auto_mode_snapshot.merge(effective_agent_budget_bytes: 0, backend_identifier: "elguapo")
    )
  end

  def stub_policy_limited_candidates
    local_snapshot = capacity_policy_snapshot(identifier: "local", kind: "local", shared: false,
      usage_buckets: { other_docker: Capacity::DockerSnapshot::Bucket.new(memory_bytes: 1.gigabyte) })
    remote_snapshot = local_snapshot.dup.tap do |snapshot|
      snapshot.backend_identifier = "elguapo"
      snapshot.backend_kind = "remote"
      snapshot.backend_shared = true
      snapshot.usage_buckets = {}
    end
    allow(Capacity::DockerSnapshot).to receive(:call) do |backend:|
      backend.identifier == "local" ? local_snapshot : remote_snapshot
    end
    allow(Capacity::Policy).to receive(:call).and_call_original
    allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
      auto_mode_snapshot.merge(effective_agent_budget_bytes: 16.gigabytes, backend_identifier: "local")
    )
  end

  def capacity_policy_snapshot(identifier:, kind:, shared:, usage_buckets: {})
    Capacity::DockerSnapshot::Snapshot.new(
      backend_identifier: identifier, backend_kind: kind, backend_shared: shared,
      docker_cpu_count: 8, docker_memory_bytes: 16.gigabytes, usage_buckets: usage_buckets,
      available_memory_bytes: 8.gigabytes, agent_container_count: 0,
      snapshot_at: Time.current, confidence: 1.0, degraded: false, degraded_reasons: []
    )
  end

  def expect_capacity_aware_decision(queued_run, planned_host:, decision_mode:)
    expect(queued_run.reload.external_metadata["planned_container_host"]).to eq(planned_host)
    expect(queued_run.reload.external_metadata.dig("host_placement_decision", "decision_mode")).to eq(decision_mode)
  end

  def provisioning_rate_denied_admission(available_at:)
    {
      allowed: false,
      reason: "global_provisioning_rate_limit",
      mode: "auto",
      selected_host: "local",
      host_active_count: 0,
      host_max_concurrent_runs: 2,
      host_available_slots: 2,
      available_slots: 0,
      global_active_count: 0,
      global_max_concurrent_executions: 50,
      global_available_slots: 50,
      effective_max_concurrent_runs: 5,
      available_memory_bytes: 16.gigabytes,
      estimated_memory_per_run_bytes: 4.gigabytes,
      reserved_agent_memory_bytes: 0,
      rate_limited_until: available_at
    }
  end

  def backing_storage_reserve_denied_admission(available_at:)
    {
      allowed: false,
      reason: "backing_storage_reserve_exhausted",
      mode: "auto",
      selected_host: "local",
      available_slots: 0,
      rate_limited_until: available_at
    }
  end

  def default_local_host_selection_result
    Containers::BackendScheduler::Result.new(
      candidate_hosts: [ "local" ],
      fallback_policy: "disabled",
      selection_source: "default",
      requested_host: "local",
      requirements_error: nil,
      compatibility_failures: {},
      health_failures: {}
    )
  end

  def runner_spend_denied_result(available_at:)
    {
      allowed: false,
      reason: "runner_infra_spend_hourly_limit_exceeded",
      rate_limited_until: available_at,
      spend_scope: "runner",
      spend_period: "hourly",
      spend_action: "fail_fast"
    }
  end

  def scoped_spend_denied_admission(scope:, available_at:)
    {
      allowed: false,
      reason: "#{scope}_infra_spend_hourly_limit_exceeded",
      mode: "auto",
      selected_host: "local",
      available_slots: 0,
      rate_limited_until: available_at,
      spend_scope: scope,
      spend_period: "hourly",
      spend_action: "park"
    }
  end

  def prepare_spend_limited_admission(job:, scope:, available_at:)
    queued_run = create_queued_run_with_policy(max_concurrent_runs: 5)
    queued_run.project.created_by.settings.update!(run_concurrency_mode: "auto")
    stub_policy_decision(local_auto_decision)
    allow(Rails.logger).to receive(:info)
    allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(auto_mode_snapshot)
    allow(Containers::BackendScheduler).to receive(:call).and_return(default_local_host_selection_result)
    allow(Capacity::RunAdmission).to receive(:preview).and_return(
      scoped_spend_denied_admission(scope: scope, available_at: available_at)
    )
    allow(job).to receive(:next_queued_run_for_scheduler).and_call_original
    queued_run
  end

  def expect_spend_limited_run(queued_run:, scope:, available_at:)
    queued_run.reload
    expect(queued_run.status).to eq("rate_limited")
    expect(queued_run.rate_limited_until).to eq(available_at)
    expect(queued_run.external_metadata["capacity_park_reason"]).to eq("#{scope}_infra_spend_hourly_limit_exceeded")
  end

  def expect_spend_scope_block(job:, queued_run:, blocked_scope:)
    case blocked_scope
    when :account
      expect(job).to have_received(:next_queued_run_for_scheduler).with(
        satisfy { |args| args.fetch(:blocked_account_ids).include?(queued_run.project.account_id) }
      ).at_least(:once)
    when :project
      expect(job).to have_received(:next_queued_run_for_scheduler).with(
        satisfy { |args| args.fetch(:blocked_project_ids).include?(queued_run.project_id) }
      ).at_least(:once)
    end
  end

  def expect_execution_rejected_event(agent_run, reason:, rate_limited_until:)
    event = ExecutionAuditEvent.for_agent_run(agent_run).by_event_name("execution.rejected").last
    expect(event.metadata).to include(
      "reason" => reason,
      "rate_limited_until" => rate_limited_until.iso8601
    )
  end

  def stub_global_provisioning_rate_limit(available_at:)
    allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(auto_mode_snapshot)
    allow(Containers::BackendScheduler).to receive(:call).and_return(default_local_host_selection_result)
    allow(Capacity::RunAdmission).to receive(:preview).and_return(
      provisioning_rate_denied_admission(available_at: available_at)
    )
  end

  def stub_unavailable_fallback_hosts(run, registry_bundle)
    disallowed = Containers::Provision::CompatibilityResult.new(
      compatible: false,
      error_message: "bind mounts unsupported"
    )
    allow(Containers::Provision).to receive(:compatibility_for)
      .with(hash_including(agent_run: run, backend: registry_bundle.fetch(:elguapo_backend), worktree_path: nil))
      .and_return(disallowed)
    allow(registry_bundle.fetch(:local_backend)).to receive(:ping).and_raise(Docker::Error::DockerError, "local down")
    allow(registry_bundle.fetch(:aws_backend)).to receive(:ping).and_raise(Docker::Error::DockerError, "aws down")
  end

  describe "#perform" do
    # @spec LLM-ROUTING-015
    context "with an API default for lightweight work" do
      let(:project) { create(:project, :with_default_runner) }
      let(:api_runner) do
        create(:runner, :api_key, user: project.created_by, runner_key: "opencode",
          provider_api_key: create(:provider_api_key, user: project.created_by, api_service_type: "openrouter"),
          config: { "opencode" => { "api_provider" => "openrouter", "model" => "openai/gpt-oss-20b" } })
      end

      before do
        stub_multi_host_registry(build_host_registry(fallback_policy: "disabled", api_key_default_host: "elguapo"))
      end

      # @spec RUNNER-FALLBACK-027 CONTAINER-RUNTIME-089
      it "leaves an automatic candidate unassigned when host capacity defers admission" do
        project.created_by.runners.where.not(id: api_runner.id).update_all(enabled_for_agent_runs: false)
        create_host_saturation_runs("elguapo" => 4)
        run = create(:agent_run, :queued, project:, runner: nil)

        described_class.new.perform

        expect(run.reload.runner_id).to be_nil
        expect(run.temporal_workflow_id).to be_nil
        expect(run.external_metadata).not_to have_key("planned_container_host")
        expect(run).not_to be_selected_runner_only
      end

      # @spec RUNNER-FALLBACK-027
      it "leaves an automatic candidate unassigned when another dispatcher wins the claim" do
        project.created_by.runners.where.not(id: api_runner.id).update_all(enabled_for_agent_runs: false)
        run = create(:agent_run, :queued, project:, runner: nil)
        expect(AgentRun).to receive(:claim_next_queued_run).with(target_id: run.id, expected_attributes: anything, assignment: anything).and_return(nil)

        described_class.new.perform

        expect(run.reload.runner_id).to be_nil
        expect(run.external_metadata).not_to have_key("planned_container_host")
        expect(temporal_client).not_to have_received(:start_workflow)
          .with(anything, hash_including(agent_run_id: run.id), any_args)
      end

      it "retains automatic analysis fallback and the text executor's default host" do
        run = create(:agent_run, :with_default_runner, :queued, project:, runner: api_runner, goal: "analyze_issue")

        described_class.new.perform

        expect(run.reload.temporal_workflow_id).to be_present
        expect(run).not_to be_selected_runner_only
        expect(run.external_metadata["planned_container_host"]).to eq("local")
      end

      # @spec LLM-ROUTING-015 @spec CONTAINER-RUNTIME-089
      it "retains automatic analysis fallback with only an account API preference" do
        stub_multi_host_registry(build_host_registry(fallback_policy: "first_healthy"))
        create(:docker_host, account: project.account, identifier: "elguapo")
        project.account.tenant_setting!.update!(api_runner_docker_host_identifier: "elguapo")
        run = create(:agent_run, :with_default_runner, :queued, project:, runner: api_runner, goal: "analyze_issue")

        described_class.new.perform

        expect(run.reload.temporal_workflow_id).to be_present
        expect(run).not_to be_selected_runner_only
        expect(run.external_metadata["planned_container_host"]).to eq("local")
      end

      it "retains automatic enhancement fallback on its ordinary host" do
        run = create(:agent_run, :with_default_runner, :queued, project:, runner: api_runner, goal: "enhance_issue")

        described_class.new.perform

        expect(run.reload.temporal_workflow_id).to be_present
        expect(run).not_to be_selected_runner_only
        expect(run.external_metadata["planned_container_host"]).to eq("elguapo")
      end

      # @spec LLM-ROUTING-015 @spec CONTAINER-RUNTIME-089
      it "binds an unbound enhancement before placement so the API host is used" do
        project.created_by.runners.where.not(id: api_runner.id).update_all(enabled_for_agent_runs: false)
        run = create(:agent_run, :with_default_runner, :queued, project:, runner: nil, goal: "enhance_issue")

        described_class.new.perform

        expect(run.reload.runner_id).to eq(api_runner.id)
        expect(run).not_to be_selected_runner_only
        expect(run.external_metadata["planned_container_host"]).to eq("elguapo")
      end

      # @spec LLM-ROUTING-015
      it "keeps an unbound analysis on the text executor's default backend" do
        project.created_by.runners.where.not(id: api_runner.id).update_all(enabled_for_agent_runs: false)
        run = create(:agent_run, :with_default_runner, :queued, project:, runner: nil, goal: "analyze_issue")

        described_class.new.perform

        expect(run.reload.runner_id).to eq(api_runner.id)
        expect(run).not_to be_selected_runner_only
        expect(run.external_metadata["planned_container_host"]).to eq("local")
      end

      it "does not admit preferred-host analysis when its actual text backend is full" do
        stub_multi_host_registry(build_host_registry(fallback_policy: "first_healthy", api_key_default_host: "elguapo"))
        create_host_saturation_runs("local" => 2)
        run = create(:agent_run, :with_default_runner, :queued, project:, runner: api_runner, goal: "analyze_issue", external_metadata: {
          "container_host_selection" => { "preferred_host" => "elguapo", "fallback" => "first_healthy" }
        })

        described_class.new.perform

        expect(run.reload.temporal_workflow_id).to be_nil
      end

      it "dispatches remote coding without scanning a saturated text backlog" do
        stub_const("#{described_class}::MAX_ITERATIONS_PER_PERFORM", 5)
        stub_multi_host_registry(build_host_registry(fallback_policy: "first_healthy", api_key_default_host: "elguapo"))
        create_host_saturation_runs("local" => 2)
        project.created_by.settings.update!(max_concurrent_runs: 20, max_parallel_agents_per_project: 20)
        6.times do |index|
          create(:agent_run, :with_default_runner, :queued, project:, runner: api_runner, goal: "analyze_issue", created_at: (10 - index).minutes.ago)
        end
        eligible = create(:agent_run, :with_default_runner, :queued, project:, runner: api_runner, created_at: 1.minute.ago)

        described_class.new.perform

        expect(eligible.reload.temporal_workflow_id).to be_present
        expect(eligible.external_metadata["planned_container_host"]).to eq("elguapo")
      end

      it "preserves an explicitly selected-only analysis runner" do
        run = create(:agent_run, :with_default_runner, :queued, project:, runner: api_runner, goal: "analyze_issue",
          external_metadata: { "runner_selection_mode" => "selected_only" })

        described_class.new.perform

        expect(run.reload).to be_selected_runner_only
        expect(run.runner_id).to eq(api_runner.id)
      end
    end

    # @spec CONTAINER-RUNTIME-089
    it "selects the API host after binding a runner-agnostic queued run" do
      project = create(:project, :with_default_runner)
      user = project.created_by
      runner = create(:runner, :api_key, user: user, runner_key: "opencode",
        provider_api_key: create(:provider_api_key, user: user, api_service_type: "openrouter"),
        config: { "opencode" => { "api_provider" => "openrouter", "model" => "openai/gpt-oss-20b" } })
      user.runners.where.not(id: runner.id).update_all(enabled_for_agent_runs: false)
      run = create(:agent_run, :with_default_runner, :queued, project: project, runner: nil)
      create(:docker_host, account: project.account, identifier: "elguapo")
      stub_multi_host_registry(build_host_registry(fallback_policy: "disabled"))
      project.account.tenant_setting!.update!(api_runner_docker_host_identifier: "elguapo")

      described_class.new.perform

      expect(run.reload.runner_id).to eq(runner.id)
      expect(run.external_metadata["planned_container_host"]).to eq("elguapo")
      expect(run.container_host).to be_nil
      expect(run).to be_selected_runner_only
    end

    # @spec CONTAINER-RUNTIME-089
    it "reroutes unclaimed API-default work when its tentative runner fails preflight" do
      project = create(:project, :with_default_runner)
      user = project.created_by
      subscription = user.runners.find_by!(runner_key: "claude", auth_type: "subscription")
      runner = create(:runner, :api_key, user: user, runner_key: "opencode",
        provider_api_key: create(:provider_api_key, user: user, api_service_type: "openrouter"),
        config: { "opencode" => { "api_provider" => "openrouter", "model" => "openai/gpt-oss-20b" } })
      user.runners.where.not(id: [ runner.id, subscription.id ]).update_all(enabled_for_agent_runs: false)
      create(:runner_state, :rate_limited, user: user, runner_name: runner.state_key)
      run = create(:agent_run, :with_default_runner, :queued, project: project, runner: runner)
      stub_multi_host_registry(build_host_registry(fallback_policy: "disabled", api_key_default_host: "elguapo"))

      described_class.new.perform

      expect(run.reload.runner_id).to eq(subscription.id)
      expect(run).not_to be_selected_runner_only
      expect(run.external_metadata["planned_container_host"]).to eq("local")
      expect(run.container_host_selection).not_to have_key("preferred_host")
      expect(run.temporal_workflow_id).to be_present
    end

    # @spec CONTAINER-RUNTIME-089
    it "preserves the admitted API pair when account placement changes after the claim" do
      project = create(:project, :with_default_runner)
      user = project.created_by
      runner = create(:runner, :api_key, user:, runner_key: "opencode",
        provider_api_key: create(:provider_api_key, user:, api_service_type: "openrouter"),
        config: { "opencode" => { "api_provider" => "openrouter", "model" => "openai/gpt-oss-20b" } })
      run = create(:agent_run, :with_default_runner, :queued, project:, runner:)
      create(:docker_host, account: project.account, identifier: "aws-runner-1")
      stub_multi_host_registry(build_host_registry(fallback_policy: "disabled", api_key_default_host: "elguapo"))
      allow(AgentRun).to receive(:claim_next_queued_run).and_wrap_original do |original, **args|
        claimed = original.call(**args)
        project.account.tenant_setting!.update!(api_runner_docker_host_identifier: "aws-runner-1")
        claimed
      end

      described_class.new.perform

      expect(run.reload).to be_selected_runner_only
      expect(run.container_host_selection).to include("preferred_host" => "elguapo", "fallback" => "disabled")
      expect(run.external_metadata["planned_container_host"]).to eq("elguapo")
      expect(run.temporal_workflow_id).to be_present
    end

    # @spec CONTAINER-RUNTIME-089
    it "does not persist a strict runner or derived host when API admission is deferred" do
      project = create(:project, :with_default_runner)
      user = project.created_by
      runner = create(:runner, :api_key, user:, runner_key: "opencode",
        provider_api_key: create(:provider_api_key, user:, api_service_type: "openrouter"),
        config: { "opencode" => { "api_provider" => "openrouter", "model" => "openai/gpt-oss-20b" } })
      run = create(:agent_run, :with_default_runner, :queued, project:, runner:)
      stub_multi_host_registry(build_host_registry(fallback_policy: "first_healthy", api_key_default_host: "elguapo"))
      allow(Capacity::RunAdmission).to receive(:preview).and_return(
        backing_storage_reserve_denied_admission(available_at: 1.minute.from_now))

      described_class.new.perform

      expect(run.reload).not_to be_selected_runner_only
      expect(run.container_host_selection).not_to have_key("preferred_host")
      expect(run.temporal_workflow_id).to be_nil
    end

    it "falls back to another host with free slots when the preferred host is full" do
      project = create(:project, :with_default_runner)
      project.created_by.settings.update!(max_concurrent_runs: 20, max_parallel_agents_per_project: 20)
      queued_run = create_preferred_host_run(project: project)
      create_host_saturation_runs("elguapo" => 4, "local" => 2)
      stub_multi_host_registry(build_host_registry)

      captured_input = nil
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        captured_input = input
        workflow_handle
      end

      described_class.new.perform

      # RDR-048 (#2947): the queue no longer eagerly persists container_host.
      # The planned placement is forwarded through the workflow input so the
      # provisioning activity can route to the right backend *before* a
      # container resource exists; container_host is updated only once the
      # backend creates/claims the resource. The admitted host is recorded in
      # external_metadata so active_count_for_host can attribute this claimed
      # run to the correct per-host ceiling during the claim window.
      expect(queued_run.reload.container_host).to be_nil
      expect(queued_run.reload.external_metadata["planned_container_host"]).to eq("aws-runner-1")
      expect(queued_run.temporal_workflow_id).to be_present
      expect(AgentRun.active_count_for_host("aws-runner-1")).to eq(1)
      expect(captured_input[:container_host]).to eq("aws-runner-1")

      event = ExecutionAuditEvent.for_agent_run(queued_run).by_event_name("execution.admitted").last
      expect(event.metadata).to include("selected_host" => "aws-runner-1")
      expect(event.correlation_id).to eq(queued_run.temporal_workflow_id)
    end

    it "logs the selected host, selection reason, and fallback chain" do
      project = create(:project, :with_default_runner)
      project.created_by.settings.update!(max_concurrent_runs: 20, max_parallel_agents_per_project: 20)
      queued_run = create_preferred_host_run(project: project)
      create_host_saturation_runs("elguapo" => 4, "local" => 2)
      stub_multi_host_registry(build_host_registry)
      allow(Rails.logger).to receive(:info)

      described_class.new.perform

      expect_host_selected_log(
        run_id: queued_run.id,
        requested_host: "elguapo",
        selected_host: "aws-runner-1",
        selection_source: "preferred",
        selection_reason: "fallback",
        fallback_policy: "first_healthy",
        fallback_chain: [ "elguapo", "local", "aws-runner-1" ]
      )
    end

    # @spec CONTAINER-RUNTIME-075
    %w[project user memory].each do |constraint|
      it "uses fallback after a host-local #{constraint} denial" do
        stub_multi_host_registry(build_host_registry)
        project = create(:project, :with_default_runner)
        user = project.created_by
        user.settings.update!(run_concurrency_mode: constraint == "memory" ? "auto" : "manual",
          max_concurrent_runs: constraint == "user" ? 1 : 10,
          max_parallel_agents_per_project: constraint == "project" ? 1 : 10)
        create(:agent_run, :with_default_runner, :running, project: project, container_host: "local")
        queued = create_preferred_host_run(project: project, host: "local")
        if constraint == "memory"
          stub_policy_decision(local_auto_decision)
          allow(Capacity::DockerSnapshot).to receive(:fetch) do |backend:|
            auto_mode_snapshot.merge(effective_agent_budget_bytes: backend.identifier == "local" ? 0 : 16.gigabytes)
          end
        end

        described_class.new.perform

        expect(queued.reload.temporal_workflow_id).to be_present
        expect(queued.external_metadata["planned_container_host"]).to eq("elguapo")
      end

      context "when every host denies its #{constraint} budget" do
        let(:project) { create(:project, :with_default_runner) }
        let(:other_user) { constraint == "project" ? project.created_by : create(:user, account: project.account) }
        let(:other_project) { create(:project, :with_default_runner, account: project.account, created_by: other_user) }
        let(:eligible) { create_host_selected_run(project: other_project, host: "local", created_at: 1.minute.ago) }

        before do
          stub_const("#{described_class}::MAX_ITERATIONS_PER_PERFORM", 5)
          stub_multi_host_registry(build_host_registry)
          user = project.created_by
          project.account.tenant_setting!.update!(queue_fairness_mode: "strict_priority")
          user.settings.update!(run_concurrency_mode: constraint == "memory" ? "auto" : "manual",
            max_concurrent_runs: constraint == "user" ? 1 : 10,
            max_parallel_agents_per_project: constraint == "project" ? 1 : 10)
          %w[local elguapo aws-runner-1].each do |host|
            create(:agent_run, :with_default_runner, :running, project: project, container_host: host)
          end
          6.times do |index|
            create(:agent_run, :with_default_runner, :queued, project: project, created_at: (20 - index).minutes.ago,
              external_metadata: { "container_host_selection" => { "preferred_host" => "local", "fallback" => "first_healthy" } })
          end
          unless other_user == user
            other_user.settings.update!(max_concurrent_runs: 1, container_memory_bytes: 1.gigabyte,
              run_concurrency_mode: constraint == "memory" ? "auto" : "manual")
          end
          eligible
          if constraint == "memory"
            stub_policy_decision(local_auto_decision)
            allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
              auto_mode_snapshot.merge(effective_agent_budget_bytes: 2.gigabytes, agent_memory_bytes: 4.gigabytes))
          end
        end

        it "bulk-skips the denied fallback backlog" do
          described_class.new.perform

          expect(eligible.reload.temporal_workflow_id).to be_present
        end
      end
    end

    # @spec CONTAINER-RUNTIME-074
    it "does not use fallback to evade a tenant owner quota" do
      stub_multi_host_registry(build_host_registry)
      project = create(:project, :with_default_runner)
      project.account.tenant_setting!.update!(max_concurrent_runs: 1)
      project.created_by.settings.update!(max_concurrent_runs: 10, max_parallel_agents_per_project: 10)
      create(:agent_run, :with_default_runner, :running, project: project, container_host: "local")
      queued = create_preferred_host_run(project: project, host: "local")

      expect(temporal_client).not_to receive(:start_workflow)
      described_class.new.perform
      expect(queued.reload.temporal_workflow_id).to be_nil
    end

    # @spec CONTAINER-RUNTIME-074
    it "blocks the saturated tenant owner for the pass instead of exhausting the iteration budget on their backlog" do
      stub_const("#{described_class}::MAX_ITERATIONS_PER_PERFORM", 5)
      stub_multi_host_registry(build_host_registry)
      project = create(:project, :with_default_runner)
      project.account.tenant_setting!.update!(max_concurrent_runs: 1)
      project.created_by.settings.update!(max_concurrent_runs: 10, max_parallel_agents_per_project: 10)
      create(:agent_run, :with_default_runner, :running, project: project, container_host: "local")
      6.times do |index|
        create_preferred_host_run(project: project, host: "local").tap do |run|
          run.update!(created_at: (20 - index).minutes.ago)
        end
      end
      eligible = create_preferred_host_run(project: create(:project, :with_default_runner), host: "local")
      allow(Rails.logger).to receive(:info)

      described_class.new.perform

      expect(eligible.reload.temporal_workflow_id).to be_present
      expect(Rails.logger).to have_received(:info).with(
        hash_including(message: "process_run_queue.capacity_denied", reason: "tenant_user_hard_ceiling")
      )
    end

    # @spec CONTAINER-RUNTIME-075
    %w[project user memory legacy].each do |constraint|
      context "with a saturated local #{constraint} backlog" do
        let(:project) { create(:project, :with_default_runner) }
        let(:eligible) { create_host_selected_run(project: project, host: "elguapo", created_at: 1.minute.ago) }
        let(:blocked) do
          Array.new(6) do |index|
            if constraint == "legacy"
              create(:agent_run, :with_default_runner, :queued, project: project, container_host: "elguapo",
                external_metadata: {}, created_at: (20 - index).minutes.ago)
            else
              create_host_selected_run(project: project, host: "local", created_at: (20 - index).minutes.ago)
            end
          end
        end

        before do
          stub_const("#{described_class}::MAX_ITERATIONS_PER_PERFORM", 5)
          stub_multi_host_registry(build_host_registry(fallback_policy: "disabled"))
          user = project.created_by
          user.settings.update!(run_concurrency_mode: constraint == "memory" ? "auto" : "manual",
            max_concurrent_runs: constraint == "user" ? 1 : 10,
            max_parallel_agents_per_project: %w[project legacy].include?(constraint) ? 1 : 10)
          create(:agent_run, :with_default_runner, :running, project: project, container_host: "local")
          blocked
          eligible
          if constraint == "memory"
            stub_policy_decision(local_auto_decision)
            allow(Capacity::DockerSnapshot).to receive(:fetch) do |backend:|
              auto_mode_snapshot.merge(effective_agent_budget_bytes: backend.identifier == "local" ? 0 : 16.gigabytes)
            end
          end
        end

        it "starts the same owner's remote work without scanning the backlog" do
          described_class.new.perform

          expect(eligible.reload.temporal_workflow_id).to be_present
          expect(eligible.external_metadata["planned_container_host"]).to eq("elguapo")
          expect(blocked.map { |run| run.reload.temporal_workflow_id }).to all(be_nil)
        end
      end
    end

    it "keeps a host-saturated run queued without blocking other host candidates for the user" do
      project = create(:project, :with_default_runner)
      project.created_by.settings.update!(max_concurrent_runs: 20, max_parallel_agents_per_project: 20)
      blocked_run = create_host_selected_run(project: project, host: "elguapo", created_at: 2.minutes.ago)
      eligible_run = create_host_selected_run(project: project, host: "aws-runner-1", created_at: 1.minute.ago)
      create_host_saturation_runs("elguapo" => 4)
      stub_multi_host_registry(build_host_registry)
      allow(Rails.logger).to receive(:info)

      described_class.new.perform

      expect(blocked_run.reload.temporal_workflow_id).to be_nil
      expect(eligible_run.reload.temporal_workflow_id).to be_present
      expect(Rails.logger).to have_received(:info).with(
        hash_including(
          message: "process_run_queue.capacity_denied",
          reason: "host_hard_ceiling",
          selected_host: "elguapo"
        )
      )
    end

    it "logs compatibility and health failures when no host can be selected" do
      project = create(:project, :with_default_runner)
      queued_run = create_preferred_host_run(project: project)
      registry_bundle = build_host_registry
      stub_multi_host_registry(registry_bundle)
      stub_unavailable_fallback_hosts(queued_run, registry_bundle)
      allow(Rails.logger).to receive(:info)

      described_class.new.perform

      expect_host_unavailable_log(
        run_id: queued_run.id,
        requested_host: "elguapo",
        fallback_chain: [ "elguapo", "local", "aws-runner-1" ],
        compatibility_failures: hash_including("elguapo" => "bind mounts unsupported"),
        health_failures: hash_including(
          "local" => a_string_including("local down"),
          "aws-runner-1" => a_string_including("aws down")
        )
      )
      # @spec AGENT-RETRY-020
      4.times { described_class.new.perform }
      expect(queued_run.reload).to be_paused
      expect(Notification.active.blocking.find_by!(subject: queued_run).description).to include("No compatible host")
    end

    it "skips a run whose runtime image selection is invalid and continues dispatching later runs" do
      project = create(:project, :with_default_runner)
      project.created_by.settings.update!(max_concurrent_runs: 2, max_parallel_agents_per_project: 2)
      poisoned_run = create_preferred_host_run(project: project)
      eligible_run = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 1.minute.from_now)
      stub_multi_host_registry(build_host_registry)
      allow(Rails.logger).to receive(:info)
      allow(ExecutionRunners::RunSpec).to receive(:resolve_architecture).and_call_original
      allow(ExecutionRunners::RunSpec).to receive(:resolve_architecture).with(poisoned_run)
        .and_raise(Containers::RuntimeImageCatalog::InactiveImageError, retired_runtime_image_error)

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      expect { described_class.new.perform }.not_to raise_error
      expect_runtime_image_selection_skip(
        poisoned_run: poisoned_run,
        eligible_run: eligible_run,
        started_ids: started_ids
      )
    end

    it "chooses the healthiest capacity-aware host instead of the first healthy fallback" do
      project = create(:project, :with_default_runner)
      queued_run = stub_capacity_aware_preferred_run(project: project)
      stub_host_capacity_snapshots(
        elguapo: { available: true, effective_agent_budget_bytes: 5.gigabytes, snapshot_at: Time.current, confidence: "high", degraded_reasons: [] },
        local: { available: true, effective_agent_budget_bytes: 7.gigabytes, snapshot_at: Time.current, confidence: "high", degraded_reasons: [] },
        aws: { available: true, effective_agent_budget_bytes: 9.gigabytes, snapshot_at: Time.current, confidence: "high", degraded_reasons: [] }
      )
      allow(Rails.logger).to receive(:info)

      described_class.new.perform

      expect_capacity_aware_decision(queued_run, planned_host: "aws-runner-1", decision_mode: "capacity_aware")
      expect(queued_run.reload.external_metadata.dig("host_placement_decision", "selected_by_capacity")).to be(true)
      expect_host_selected_log(
        run_id: queued_run.id,
        requested_host: "elguapo",
        selected_host: "aws-runner-1",
        selection_source: "preferred",
        selection_reason: "capacity_aware",
        fallback_policy: "capacity_aware",
        fallback_chain: [ "elguapo", "local", "aws-runner-1" ]
      )
    end

    it "falls back to manual first-healthy ordering when capacity snapshots are degraded" do
      project = create(:project, :with_default_runner)
      queued_run = stub_capacity_aware_preferred_run(project: project)
      stub_host_capacity_snapshots(
        elguapo: { available: false, reason: "docker_timeout", degraded_reasons: [ "docker_timeout" ], snapshot_at: Time.current, confidence: "low" },
        local: { available: true, effective_agent_budget_bytes: 9.gigabytes, snapshot_at: Time.current, confidence: "high", degraded_reasons: [] },
        aws: { available: true, effective_agent_budget_bytes: 9.gigabytes, snapshot_at: Time.current, confidence: "high", degraded_reasons: [] }
      )

      described_class.new.perform

      expect_capacity_aware_decision(queued_run, planned_host: "elguapo", decision_mode: "capacity_aware_fallback")
    end

    it "falls back to manual first-healthy ordering when capacity snapshots are stale" do
      project = create(:project, :with_default_runner)
      queued_run = stub_capacity_aware_preferred_run(project: project)
      stub_host_capacity_snapshots(
        elguapo: { available: false, reason: "docker_unavailable", degraded_reasons: [ "stale_cache", "docker_unavailable" ], snapshot_at: 3.minutes.ago, confidence: "low" },
        local: { available: true, effective_agent_budget_bytes: 9.gigabytes, snapshot_at: Time.current, confidence: "high", degraded_reasons: [] },
        aws: { available: true, effective_agent_budget_bytes: 9.gigabytes, snapshot_at: Time.current, confidence: "high", degraded_reasons: [] }
      )

      described_class.new.perform

      expect_capacity_aware_decision(queued_run, planned_host: "elguapo", decision_mode: "capacity_aware_fallback")
    end

    it "starts the oldest queued run when capacity is available" do # @spec TEMPORAL-ORCHESTRATION-005
      queued_run = create(:agent_run, :with_default_runner, :queued, project: create_project_with_managed_claude, created_at: 2.minutes.ago)
      create(:agent_run, :with_default_runner, :queued, project: create_project_with_managed_claude, created_at: 1.minute.ago)

      expect(temporal_client).to receive(:start_workflow).with(
        Workflows::AgentExecutionWorkflow,
        hash_including(agent_run_id: queued_run.id),
        hash_including(
          task_queue: "paid-agent-tasks",
          priority: temporal_priority_for(queued_run)
        )
      ).and_return(workflow_handle)

      job.perform

      queued_run.reload
      expect(queued_run.status).to eq("running")
      expect(queued_run.started_at).to be_nil
      expect(queued_run.temporal_workflow_id).to be_present
      expect(LiveDashboardBroadcastJob).to have_been_enqueued.with(
        queued_run.project.account_id,
        queued_run.id,
        refresh_queue_preview: true
      )
    end

    # @spec AUTOMATION-PHASES-013
    it "rechecks phase authorization after claiming an automatic run" do
      project = create_project_with_managed_claude(auto_pick_enabled: true)
      issue = create(:issue, project:, github_state: "open")
      queued_run = create(:agent_run, :with_default_runner, :queued, project:, issue:, goal: "create_pr", trigger_type: "automatic")
      FeatureFlags.enable!(:automation_phases, project:)
      allow(Automation::RolloutGuard).to receive(:enabled?).with(project).and_return(true)

      allow(AgentRun).to receive(:claim_next_queued_run).and_wrap_original do |original, **kwargs|
        claimed = original.call(**kwargs)
        project.update!(Automation::PhaseSettings::SETTINGS_KEY => {
          Automation::PhaseSettings::PHASES_KEY => { "coding" => false }
        }) if claimed
        claimed
      end

      expect(temporal_client).not_to receive(:start_workflow)

      job.perform

      expect(queued_run.reload).to have_attributes(status: "cancelled", temporal_workflow_id: AgentRun::CLAIMED_SENTINEL)
    end

    # @spec AUTOMATION-PHASES-013
    it "rechecks a revoked continuation grant after claiming an automatic run" do
      project = create_project_with_managed_claude(auto_pick_enabled: true)
      issue = create(:issue, project:, github_state: "open")
      queued_run = create(:agent_run, :with_default_runner, :queued, project:, issue:, goal: "create_pr", trigger_type: "automatic")
      grant = create(:work_item_continuation_grant, project:, issue:, start_phase: "coding", endpoint: "merge")
      project.update!(Automation::PhaseSettings::SETTINGS_KEY => {
        Automation::PhaseSettings::PHASES_KEY => { "coding" => false }
      })
      FeatureFlags.enable!(:automation_phases, project:)
      allow(Automation::RolloutGuard).to receive(:enabled?).with(project).and_return(true)

      allow(AgentRun).to receive(:claim_next_queued_run).and_wrap_original do |original, **kwargs|
        claimed = original.call(**kwargs)
        grant.revoke! if claimed
        claimed
      end

      expect(temporal_client).not_to receive(:start_workflow)

      job.perform

      expect(queued_run.reload).to have_attributes(status: "cancelled", temporal_workflow_id: AgentRun::CLAIMED_SENTINEL)
    end

    it "starts multiple queued runs up to user capacity" do
      project = create_project_with_managed_claude
      project.created_by.settings.update!(max_concurrent_runs: 2)
      older = create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "manual", created_at: 2.minutes.ago)
      newer = create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "manual", created_at: 1.minute.ago)

      expect(temporal_client).to receive(:start_workflow).twice.and_return(workflow_handle)

      described_class.new.perform

      expect(older.reload.status).to eq("running")
      expect(newer.reload.status).to eq("running")
    end

    it "keeps auto-mode runs queued when Docker capacity is insufficient" do
      project = create(:project, :with_default_runner)
      user = project.created_by
      user.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: nil)
      queued_run = create(:agent_run, :with_default_runner, :queued, project: project)
      stub_auto_mode_capacity(auto_mode_snapshot)

      expect(temporal_client).not_to receive(:start_workflow)

      described_class.new.perform

      expect(queued_run.reload.temporal_workflow_id).to be_nil
      expect(queued_run.status).to eq("queued")
    end

    it "bulk-skips an auto-mode user's backlog when Docker capacity is insufficient" do
      stub_const("#{described_class}::MAX_ITERATIONS_PER_PERFORM", 5)

      blocked_project = create_project_with_managed_claude
      blocked_user = blocked_project.created_by
      blocked_user.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: nil)
      10.times do |i|
        create(:agent_run, :with_default_runner, :queued, project: blocked_project, created_at: (20 - i).minutes.ago)
      end

      eligible_project = create_project_with_managed_claude
      eligible_run = create(:agent_run, :with_default_runner, :queued, project: eligible_project, created_at: 1.minute.ago)

      stub_auto_mode_capacity(auto_mode_snapshot)

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      described_class.new.perform

      expect(started_ids).to eq([ eligible_run.id ])
    end

    it "keeps project-level blocking scoped when auto mode degrades to manual admission" do
      blocked_project = create_project_with_managed_claude
      blocked_user = blocked_project.created_by
      blocked_user.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: nil, max_parallel_agents_per_project: 1)
      create(:agent_run, :with_default_runner, :running, project: blocked_project)
      create(:agent_run, :with_default_runner, :queued, project: blocked_project, created_at: 2.minutes.ago)
      eligible_project = create_project_with_managed_claude(account: blocked_project.account, created_by: blocked_user)
      eligible_run = create(:agent_run, :with_default_runner, :queued, project: eligible_project, created_at: 1.minute.ago)
      stub_auto_mode_capacity(available: false, reason: "docker_timeout",
        snapshot_at: Time.current, confidence: "low")
      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end
      described_class.new.perform
      expect(started_ids).to eq([ eligible_run.id ])
    end

    it "reuses one Docker snapshot per queue pass" do
      project = create_project_with_managed_claude
      user = project.created_by
      user.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: nil)
      create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "manual", created_at: 2.minutes.ago)
      create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "manual", created_at: 1.minute.ago)
      stub_auto_mode_capacity(
        available: true,
        effective_agent_budget_bytes: 16 * 1024 * 1024 * 1024,
        snapshot_at: Time.current,
        confidence: "high",
        docker_memory_bytes: 32 * 1024 * 1024 * 1024
      )

      described_class.new.perform

      expect(Capacity::DockerSnapshot).to have_received(:fetch).once
    end

    it "caches reserved local agent memory across auto-mode admissions in one queue pass" do
      project = create_project_with_managed_claude
      user = project.created_by
      user.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: nil)
      running_run = create(:agent_run, :with_default_runner, :running, project: project, container_host: Containers::LOCAL_BACKEND_KEY.to_s)
      create(:container_metric, agent_run: running_run, memory_limit_bytes: 6.gigabytes, recorded_at: 1.minute.ago)
      create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "manual", created_at: 2.minutes.ago)
      create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "manual", created_at: 1.minute.ago)
      stub_auto_mode_capacity(
        available: true,
        effective_agent_budget_bytes: 20.gigabytes,
        snapshot_at: Time.current,
        confidence: "high",
        docker_memory_bytes: 32.gigabytes
      )

      queries = capture_queries do
        described_class.new.perform
      end

      expect(queries.grep(/FROM "container_metrics"/).size).to eq(1)
    end

    it "accounts for manual-mode run memory within an auto-mode queue pass" do
      # Scenario: auto-mode user A has two queued runs; manual-mode user B has one.
      # Docker budget is exactly 2 × DEFAULT_ESTIMATED_MEMORY_BYTES (4 GB each = 8 GB).
      # Once both runs reserve 4 GB each, A's second run must be blocked.
      auto_project = create_project_with_managed_claude
      auto_user = auto_project.created_by
      auto_user.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: nil)

      manual_project = create_project_with_managed_claude
      manual_project.created_by.settings.update!(max_concurrent_runs: 10)

      auto_run1 = create(:agent_run, :with_default_runner, :queued, project: auto_project, created_at: 5.minutes.ago)
      manual_run  = create(:agent_run, :with_default_runner, :queued, project: manual_project, created_at: 3.minutes.ago)
      auto_run2   = create(:agent_run, :with_default_runner, :queued, project: auto_project, created_at: 1.minute.ago)

      stub_auto_mode_capacity(
        available: true,
        effective_agent_budget_bytes: 2 * Capacity::RunAdmission::DEFAULT_ESTIMATED_MEMORY_BYTES,
        snapshot_at: Time.current,
        confidence: "high",
        docker_memory_bytes: 16.gigabytes
      )

      described_class.new.perform

      expect(auto_run1.reload.temporal_workflow_id).to be_present
      expect(manual_run.reload.temporal_workflow_id).to be_present
      expect(auto_run2.reload.temporal_workflow_id).to be_nil
    end

    it "stops when user capacity is exhausted" do
      project = create(:project, :with_default_runner)
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 2)
      create(:agent_run, :with_default_runner, :running, project: project)
      create(:agent_run, :with_default_runner, :running, project: project)
      queued_run = create(:agent_run, :with_default_runner, :queued, project: project)

      expect(temporal_client).not_to receive(:start_workflow)

      described_class.new.perform

      expect(queued_run.reload.status).to eq("queued")
    end

    it "does nothing when no queued runs exist" do
      create(:agent_run, :with_default_runner, :running)

      expect(temporal_client).not_to receive(:start_workflow)

      described_class.new.perform
    end

    it "uses the account id as the Temporal fairness key" do
      queued_run = create(:agent_run, :with_default_runner, :queued, project: create_project_with_managed_claude)

      expect(temporal_client).to receive(:start_workflow).with(
        Workflows::AgentExecutionWorkflow,
        hash_including(agent_run_id: queued_run.id),
        hash_including(
          priority: temporal_priority_for(queued_run)
        )
      ).and_return(workflow_handle)

      job.perform
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    it "allows the queued-run activity to resume the scheduler-admitted running run" do
      queued_run = create(:agent_run, :with_default_runner, :queued, :automatic, project: create_project_with_managed_claude)
      resumed_result = nil

      allow(temporal_client).to receive(:start_workflow) do |_workflow, input, **_options|
        expect(queued_run.reload.status).to eq("running")
        resumed_result = Activities::CreateAgentRunActivity.new.execute(input)
        workflow_handle
      end

      job.perform

      expect(resumed_result).to include(agent_run_id: queued_run.id)
      expect(queued_run.reload.status).to eq("running")
      expect(queued_run.temporal_workflow_id).to be_present
    end

    it "dispatches an operator-prioritized coding retry with its Temporal priority" do # @spec QUEUE-TIER-009
      project = create_project_with_managed_claude(auto_pick_enabled: true)
      issue = create(:issue, project:, github_state: "open")
      queued_run = create(:agent_run, :with_default_runner, :queued, :automatic, project:, issue:, goal: "create_pr", auto_pick: true,
        operator_coding_priority_requested_at: Time.current)
      priority = Temporalio::Priority.new(priority_key: 2, fairness_key: queued_run.project.account_id.to_s)

      expect(temporal_client).to receive(:start_workflow).with(
        Workflows::AgentExecutionWorkflow,
        hash_including(agent_run_id: queued_run.id),
        hash_including(priority:)
      ).and_return(workflow_handle)

      job.perform
    end

    it "selects an explicit prerequisite before an ordinary PR in the same fair-share cohort" do # @spec QUEUE-TIER-009
      project = create_project_with_managed_claude(auto_pick_enabled: true)
      project.created_by.settings.update!(max_concurrent_runs: 1)
      prerequisite_issue = create(:issue, project:, github_state: "open")
      ordinary_issue = create(:issue, project:, github_state: "open")
      prerequisite = create(:agent_run, :with_default_runner, :queued, :automatic, project:, issue: prerequisite_issue,
        goal: "create_pr", auto_pick: true, operator_coding_priority_requested_at: Time.current)
      ordinary_pr = create(:agent_run, :with_default_runner, :queued, :automatic, :existing_pr, project:, issue: ordinary_issue,
        goal: "create_pr", created_at: 1.minute.ago)

      job.perform

      expect(prerequisite.reload).to have_attributes(status: "running")
      expect(prerequisite.temporal_workflow_id).to be_present
      expect(ordinary_pr.reload).to have_attributes(status: "queued", temporal_workflow_id: nil)
    end

    it "keeps the account id as the Temporal fairness key for strict-priority accounts" do
      queued_run = create(:agent_run, :with_default_runner, :queued, project: create_project_with_managed_claude)
      queued_run.project.account.tenant_setting!.update!(queue_fairness_mode: "strict_priority")

      expect(temporal_client).to receive(:start_workflow).with(
        Workflows::AgentExecutionWorkflow,
        hash_including(agent_run_id: queued_run.id),
        hash_including(
          priority: temporal_priority_for(queued_run)
        )
      ).and_return(workflow_handle)

      job.perform

      expect(temporal_priority_for(queued_run).fairness_key).to eq(queued_run.project.account_id.to_s)
    end

    it "keeps strict-priority accounts isolated in Temporal fairness buckets" do
      first_run, second_run = create_strict_priority_vs_strict_priority_runs

      expect(temporal_priority_for(first_run).fairness_key).to eq(first_run.project.account_id.to_s)
      expect(temporal_priority_for(second_run).fairness_key).to eq(second_run.project.account_id.to_s)
      expect(temporal_priority_for(first_run).fairness_key).not_to eq(temporal_priority_for(second_run).fairness_key)
    end

    it "does not let a strict-priority account globally outrank an idle fair-share account" do
      _strict_run, fair_run = create_strict_priority_vs_fair_share_runs

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      described_class.new.perform

      expect(started_ids.first).to eq(fair_run.id)
    end

    it "does not let one strict-priority account globally outrank another account's idle work" do
      _busy_run, idle_run = create_strict_priority_vs_strict_priority_runs

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      described_class.new.perform

      expect(started_ids.first).to eq(idle_run.id)
    end

    it "processes runs in FIFO order within the same priority" do
      project = create_project_with_managed_claude
      project.created_by.settings.update!(max_concurrent_runs: 1)
      older = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 3.minutes.ago)
      newer = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 1.minute.ago)

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      described_class.new.perform

      expect(started_ids).to eq([ older.id ])
      expect(older.reload.status).to eq("running")
      expect(newer.reload.status).to eq("queued")
    end

    it "starts manual runs before automatic runs regardless of creation time" do
      project = create_project_with_managed_claude
      project.created_by.settings.update!(max_concurrent_runs: 1)
      auto = create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "automatic", created_at: 3.minutes.ago)
      manual = create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "manual", created_at: 1.minute.ago)

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      described_class.new.perform

      expect(started_ids).to eq([ manual.id ])
      expect(manual.reload.status).to eq("running")
      expect(auto.reload.status).to eq("queued")
    end

    it "starts an older queued manual run before a later auto-continue followup" do
      project = create_project_with_managed_claude
      project.created_by.settings.update!(max_concurrent_runs: 1)
      manual = create(:agent_run, :with_default_runner, :queued, :manual, project: project, created_at: 2.minutes.ago)
      followup_issue = create(:issue, project: project)
      auto_continue = create(:agent_run, :with_default_runner, :queued, :automatic, :existing_pr,
        project: project, issue: followup_issue, created_at: 1.minute.ago)

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      described_class.new.perform

      expect(started_ids).to eq([ manual.id ])
      expect(manual.reload.status).to eq("running")
      expect(auto_continue.reload.status).to eq("queued")
    end

    it "starts review runs before create_pr runs when scheduler priorities tie" do
      project = create_project_with_managed_claude
      project.created_by.settings.update!(max_concurrent_runs: 1)
      create_pr_run = create(:agent_run, :with_default_runner, :queued, :automatic, :existing_pr,
        project: project, goal: "create_pr", source_pull_request_number: 42, created_at: 2.minutes.ago)
      review_run = create(:agent_run, :with_default_runner, :queued, :automatic, :review_goal,
        project: project, source_pull_request_number: 43, created_at: 1.minute.ago)

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      described_class.new.perform

      expect(started_ids).to eq([ review_run.id ])
      expect(review_run.reload.temporal_workflow_id).to be_present
      expect(create_pr_run.reload.temporal_workflow_id).to be_nil
    end

    it "uses spare capacity for lower-priority work after claiming a manual run" do
      project = create_project_with_managed_claude
      project.created_by.settings.update!(max_concurrent_runs: 2)
      manual = create(:agent_run, :with_default_runner, :queued, :manual, project: project, goal: "review", source_pull_request_number: 42,
        created_at: 2.minutes.ago)
      p1_issue = create(:issue, project: project, labels: [ "P1" ])
      p1_run = create(:agent_run, :with_default_runner, :queued, :automatic, project: project, issue: p1_issue, created_at: 1.minute.ago)

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      described_class.new.perform

      expect(started_ids).to eq([ manual.id, p1_run.id ])
      expect(manual.reload.temporal_workflow_id).to be_present
      expect(p1_run.reload.temporal_workflow_id).to be_present
    end

    it "uses spare capacity while higher-priority work from the same project is claimed" do
      project = create_project_with_managed_claude
      project.created_by.settings.update!(max_concurrent_runs: 2)
      create(:agent_run, :with_default_runner, :queued, :manual, project: project, goal: "review", source_pull_request_number: 42,
        temporal_workflow_id: AgentRun::CLAIMED_SENTINEL)
      p1_issue = create(:issue, project: project, labels: [ "P1" ])
      p1_run = create(:agent_run, :with_default_runner, :queued, :automatic, project: project, issue: p1_issue)

      expect(temporal_client).to receive(:start_workflow).with(
        Workflows::AgentExecutionWorkflow,
        hash_including(agent_run_id: p1_run.id),
        hash_including(task_queue: "paid-agent-tasks")
      ).and_return(workflow_handle)

      described_class.new.perform

      expect(p1_run.reload.temporal_workflow_id).to be_present
    end

    it "uses spare capacity for lower-priority work while higher-priority work from the same project is running" do
      project = create_project_with_managed_claude
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 10)

      p1_issue = create(:issue, project: project, github_number: 100, labels: [ "P1" ])
      create(:agent_run, :with_default_runner, :running, project: project, trigger_type: "automatic", issue: p1_issue)
      p2_issue = create(:issue, project: project, github_number: 200, labels: [ "P2" ])
      p2_run = create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "automatic", issue: p2_issue)

      expect(temporal_client).to receive(:start_workflow).with(
        Workflows::AgentExecutionWorkflow,
        hash_including(agent_run_id: p2_run.id),
        hash_including(task_queue: "paid-agent-tasks")
      ).and_return(workflow_handle)

      described_class.new.perform

      expect(p2_run.reload.temporal_workflow_id).to be_present
    end

    it "does not start lower-priority work when the same project is at its concurrency cap" do
      project = create(:project, :with_default_runner)
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 10, max_parallel_agents_per_project: 3)

      3.times do |i|
        p1_issue = create(:issue, project: project, github_number: 100 + i, labels: [ "P1" ])
        create(:agent_run, :with_default_runner, :running, project: project, trigger_type: "automatic", issue: p1_issue)
      end
      p2_issue = create(:issue, project: project, github_number: 200, labels: [ "P2" ])
      p2_run = create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "automatic", issue: p2_issue)

      expect(temporal_client).not_to receive(:start_workflow)

      described_class.new.perform

      expect(p2_run.reload.temporal_workflow_id).to be_nil
    end

    it "does not let paused or completed higher-priority work block lower-priority work" do
      project = create_project_with_managed_claude
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 10)

      # A P1 blocked/paused (e.g. quality pause or awaiting input) and a P1
      # whose run already finished (PR now sitting in review) are not in
      # flight, so neither should preempt runnable lower-priority work.
      paused_p1 = create(:issue, project: project, github_number: 1, labels: [ "P1" ])
      create(:agent_run, :with_default_runner, :paused, project: project, trigger_type: "automatic", issue: paused_p1)
      done_p1 = create(:issue, project: project, github_number: 2, labels: [ "P1" ])
      create(:agent_run, :with_default_runner, :completed, project: project, trigger_type: "automatic", issue: done_p1)

      p2_issue = create(:issue, project: project, github_number: 3, labels: [ "P2" ])
      p2_run = create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "automatic", issue: p2_issue)

      expect(temporal_client).to receive(:start_workflow).with(
        Workflows::AgentExecutionWorkflow,
        hash_including(agent_run_id: p2_run.id),
        hash_including(task_queue: "paid-agent-tasks")
      ).and_return(workflow_handle)

      described_class.new.perform

      expect(p2_run.reload.temporal_workflow_id).to be_present
    end

    it "lets a queued run start when only lower-priority work is in flight" do
      project = create_project_with_managed_claude
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 10)

      # A lower-priority auto-pick run is in flight; it must not block higher-priority queued work.
      create(:agent_run, :with_default_runner, :running, project: project, trigger_type: "automatic")
      p2_issue = create(:issue, project: project, github_number: 200, labels: [ "P2" ])
      p2_run = create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "automatic", issue: p2_issue)

      expect(temporal_client).to receive(:start_workflow).with(
        Workflows::AgentExecutionWorkflow,
        hash_including(agent_run_id: p2_run.id),
        hash_including(task_queue: "paid-agent-tasks")
      ).and_return(workflow_handle)

      described_class.new.perform

      expect(p2_run.reload.temporal_workflow_id).to be_present
    end

    it "uses spare capacity for equal-priority queued work from the same project" do
      project = create_project_with_managed_claude
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 10)

      running_p1 = create(:issue, project: project, github_number: 10, labels: [ "P1" ])
      create(:agent_run, :with_default_runner, :running, project: project, trigger_type: "automatic", issue: running_p1)
      queued_p1 = create(:issue, project: project, github_number: 11, labels: [ "P1" ])
      p1_run = create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "automatic", issue: queued_p1)

      expect(temporal_client).to receive(:start_workflow).with(
        Workflows::AgentExecutionWorkflow,
        hash_including(agent_run_id: p1_run.id),
        hash_including(task_queue: "paid-agent-tasks")
      ).and_return(workflow_handle)

      described_class.new.perform

      expect(p1_run.reload.temporal_workflow_id).to be_present
    end

    it "keeps the run claimed for stale cleanup and continues when workflow start fails" do
      failing_run = create(:agent_run, :with_default_runner, :queued, project: create_project_with_managed_claude, created_at: 2.minutes.ago)
      good_run = create(:agent_run, :with_default_runner, :queued, project: create_project_with_managed_claude, created_at: 1.minute.ago)

      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        raise StandardError, "Connection refused" if input[:agent_run_id] == failing_run.id
        workflow_handle
      end

      described_class.new.perform

      expect(failing_run.reload.status).to eq("queued")
      expect(failing_run.configuration_bundle).to be_present
      expect(failing_run.reload.error_message).to include("Connection refused")
      # temporal_workflow_id is intentionally kept on workflow-start errors so
      # StaleRunDetectorJob can retry canceling a potentially orphaned
      # workflow before the run becomes startable again.
      expect(failing_run.reload.temporal_workflow_id).to be_present
      expect(failing_run.reload.provisioning_started_at).to be_nil
      expect(failing_run.reload.external_metadata["provisioning_started_at"]).to be_nil
      expect(failing_run.reload.external_metadata["infrastructure_spend"]).to be_nil
      expect(good_run.reload.status).to eq("running")
    end

    it "does not enqueue finished-run followups when workflow start cleanup is pending" do
      failing_run = create(:agent_run, :with_default_runner, :queued, project: create_project_with_managed_claude)

      allow(temporal_client).to receive(:start_workflow).and_raise(StandardError, "Connection refused")

      described_class.new.perform

      expect(QualityMetricsCollectionJob).not_to have_been_enqueued.with(failing_run.id)
      expect(AnomalyDetectionJob).not_to have_been_enqueued.with(failing_run.id)
      expect(failing_run.reload.status).to eq("queued")
      expect(failing_run.temporal_workflow_id).to be_present
    end

    # @spec INFRA-SPEND-002
    # @spec OBSERVABILITY-002
    it "records provisioning spend metadata only after workflow start succeeds" do
      queued_run = create(:agent_run, :with_default_runner, :queued, project: create_project_with_managed_claude)

      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        run = AgentRun.find(input[:agent_run_id])

        expect(run.provisioning_started_at).to be_nil
        expect(run.external_metadata["provisioning_started_at"]).to be_nil
        expect(run.external_metadata["infrastructure_spend"]).to be_nil
        expect(run.external_metadata["requested_resources"]).to be_present

        workflow_handle
      end

      described_class.new.perform

      queued_run.reload
      expect(queued_run.status).to eq("running")
      expect(queued_run.provisioning_started_at).to be_present
      expect(queued_run.external_metadata["provisioning_started_at"]).to be_present
      expect(queued_run.external_metadata.dig("infrastructure_spend", "rate_cents_per_hour")).to be_present
      expect(queued_run.external_metadata["requested_resources"]).to be_present
    end

    # @spec INFRA-SPEND-002
    # @spec OBSERVABILITY-002
    it "cancels and fails the run when provisioning metadata persistence fails after workflow start" do
      queued_run = create(:agent_run, :with_default_runner, :queued)

      allow(job).to receive(:record_provisioning_start!).and_raise(StandardError, "metadata write failed")
      expect(workflow_handle).to receive(:cancel)

      result = job.send(:start_claimed_run, queued_run)

      expect(result).to be(false)
      expect(queued_run.reload.status).to eq("failed")
      expect(queued_run.error_message).to include("metadata write failed")
      expect(queued_run.temporal_workflow_id).to be_present
      expect(queued_run.provisioning_started_at).to be_nil
      expect(queued_run.external_metadata["provisioning_started_at"]).to be_nil
      expect(queued_run.external_metadata["infrastructure_spend"]).to be_nil
    end

    # @spec OBSERVABILITY-002
    it "keeps the run claimed when post-start cancellation cannot be confirmed" do
      queued_run = create(:agent_run, :with_default_runner, :queued)

      allow(job).to receive(:record_provisioning_start!).and_raise(StandardError, "metadata write failed")
      allow(workflow_handle).to receive(:cancel).and_raise(StandardError, "cancel timed out")

      result = job.send(:start_claimed_run, queued_run)

      expect(result).to be(false)
      expect(queued_run.reload.status).to eq("queued")
      expect(queued_run.error_message).to include("metadata write failed")
      expect(queued_run.temporal_workflow_id).to be_present
      expect(queued_run.provisioning_started_at).to be_nil
      expect(queued_run.external_metadata["provisioning_started_at"]).to be_nil
      expect(queued_run.external_metadata["infrastructure_spend"]).to be_nil
    end

    # @spec OBSERVABILITY-002
    it "keeps the run claimed when Temporal reports NOT_FOUND during post-start cancellation" do
      queued_run = create(:agent_run, :with_default_runner, :queued)
      error = Temporalio::Error::RPCError.allocate
      allow(error).to receive(:code).and_return(Temporalio::Error::RPCError::Code::NOT_FOUND)

      allow(job).to receive(:record_provisioning_start!).and_raise(StandardError, "metadata write failed")
      allow(workflow_handle).to receive(:cancel).and_raise(error)

      result = job.send(:start_claimed_run, queued_run)

      expect(result).to be(false)
      expect(queued_run.reload.status).to eq("queued")
      expect(queued_run.error_message).to include("metadata write failed")
      expect(queued_run.temporal_workflow_id).to be_present
      expect(queued_run.provisioning_started_at).to be_nil
      expect(queued_run.external_metadata["provisioning_started_at"]).to be_nil
      expect(queued_run.external_metadata["infrastructure_spend"]).to be_nil
    end

    it "admits a claimed run even when unrelated validations drift after queueing" do
      queued_run = create(:agent_run, :with_default_runner, :queued)
      other_user = create(:user)
      queued_run.update_columns(initiating_user_id: other_user.id)
      allow(ConfigurationBundles::AssignToRun).to receive(:call)

      result = job.send(:start_claimed_run, queued_run)

      expect(result).to be(true)
      expect(queued_run.reload.status).to eq("running")
      expect(queued_run.temporal_workflow_id).to be_present
      expect(queued_run.started_at).to be_nil
    end

    # @spec CONFIDENCE-DELIVERY-009
    it "cancels a queued confidence-delivery run when its admitted snapshot changes" do
      project = create(:project, :with_default_runner)
      issue = create(:issue, project: project)
      feature = create(:feature_intent, :confidence_driven, project: project)
      initial_mapping = confidence_delivery_mapping(scope_revision: "scope-v1")
      link = create(:feature_intent_issue, feature_intent: feature, issue: issue,
        release_state: "released",
        readiness_mapping: initial_mapping,
        release_snapshot: confidence_delivery_snapshot(project:, mapping: initial_mapping))
      queued_run = create(:agent_run, :with_default_runner, :queued, project: project, issue: issue, goal: "create_pr")
      expect(queued_run.base_commit_sha).to eq("a" * 40)
      expect(queued_run.confidence_delivery_snapshot).to include("scope_revision" => "scope-v1")

      changed_mapping = confidence_delivery_mapping(scope_revision: "scope-v2")
      link.update!(readiness_mapping: changed_mapping)

      expect(temporal_client).not_to receive(:start_workflow)

      result = job.send(:start_claimed_run, queued_run)

      expect(result).to eq(:feature_intent_held)
      expect(queued_run.reload.status).to eq("cancelled")
      expect(queued_run.error_message).to include("revision changed before dispatch")
    end

    # @spec FEATURE-APPROVAL-024 — runs queued before approved_design_revision
    # existed have it nil while base_commit_sha already carries the admitted
    # revision; dispatch must not treat that nil as a provenance mismatch.
    it "admits a queued run with legacy nil approved_design_revision matching the admitted revision" do
      project = create(:project, :with_default_runner)
      issue = create(:issue, project: project)
      feature = create(:feature_intent, project: project, approved_design_revision: "a" * 40)
      create(:feature_intent_issue, feature_intent: feature, issue: issue)
      queued_run = create(:agent_run, :with_default_runner, :queued, project: project, issue: issue, goal: "create_pr")
      expect(queued_run.base_commit_sha).to eq("a" * 40)
      queued_run.update_columns(approved_design_revision: nil)

      result = job.send(:start_claimed_run, queued_run)

      expect(result).to be(true)
      expect(queued_run.reload.status).to eq("running")
    end

    # @spec FEATURE-APPROVAL-023 @spec FEATURE-APPROVAL-024
    it "admits a resumed non-feature create PR run with its prior checkout revision" do
      issue = create(:issue, project: create_project_with_managed_claude)
      agent_run = create(:agent_run, :with_default_runner, :running, project: issue.project, issue: issue, goal: "create_pr",
        base_commit_sha: "a" * 40)
      agent_run.pause!(violation_type: "loop_detected")
      agent_run.resume!

      described_class.new.perform

      expect(agent_run.reload.status).to eq("running")
    end

    it "fails run when project owner cannot be resolved" do
      job = described_class.new
      project = create(:project, :with_default_runner)
      queued_run = create(:agent_run, :with_default_runner, :queued, project: project)
      allow(project).to receive(:effective_owner).and_return(nil)
      allow(queued_run).to receive(:project).and_return(project)
      allow(job).to receive(:next_queued_run_for_scheduler).and_return(queued_run, nil)

      expect(temporal_client).not_to receive(:start_workflow)

      job.perform

      expect(queued_run.reload.status).to eq("failed")
      expect(queued_run.error_message).to include("Cannot resolve project owner")
    end

    it "re-queues run when user concurrency limit is reached" do
      project = create(:project, :with_default_runner)
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 1)
      create(:agent_run, :with_default_runner, :running, project: project)
      queued_run = create(:agent_run, :with_default_runner, :queued, project: project)

      expect(temporal_client).not_to receive(:start_workflow)

      described_class.new.perform

      expect(queued_run.reload.status).to eq("queued")
    end

    it "does not start a run when the project parallel limit is already reached" do
      project = create(:project, :with_default_runner)
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 10, max_parallel_agents_per_project: 1)
      create(:agent_run, :with_default_runner, :running, project: project)
      queued_run = create(:agent_run, :with_default_runner, :queued, project: project)

      expect(temporal_client).not_to receive(:start_workflow)

      described_class.new.perform

      expect(queued_run.reload.status).to eq("queued")
    end

    it "does not start queued runs when the account's scheduler is paused" do
      paused_account = create(:account, scheduler_paused_at: Time.current)
      paused_project = create(:project, :with_default_runner, account: paused_account, created_by: create(:user, account: paused_account))
      paused_run = create(:agent_run, :with_default_runner, :queued, project: paused_project)

      expect(temporal_client).not_to receive(:start_workflow)

      described_class.new.perform

      expect(paused_run.reload.status).to eq("queued")
    end

    it "still starts queued runs for accounts whose scheduler is not paused" do
      paused_account = create(:account, scheduler_paused_at: Time.current)
      paused_project = create_project_with_managed_claude(account: paused_account, created_by: create(:user, account: paused_account))
      paused_run = create(:agent_run, :with_default_runner, :queued, project: paused_project, created_at: 2.minutes.ago)

      active_project = create_project_with_managed_claude
      active_run = create(:agent_run, :with_default_runner, :queued, project: active_project, created_at: 1.minute.ago)

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      described_class.new.perform

      expect(started_ids).to eq([ active_run.id ])
      expect(active_run.reload.status).to eq("running")
      expect(paused_run.reload.status).to eq("queued")
    end

    it "skips blocked user and starts runs for other users" do
      blocked_project = create_project_with_managed_claude
      blocked_user = blocked_project.created_by
      blocked_user.settings.update!(max_concurrent_runs: 1)
      create(:agent_run, :with_default_runner, :running, project: blocked_project)
      blocked_run = create(:agent_run, :with_default_runner, :queued, project: blocked_project, created_at: 2.minutes.ago)

      other_project = create_project_with_managed_claude
      eligible_run = create(:agent_run, :with_default_runner, :queued, project: other_project, created_at: 1.minute.ago)

      expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

      described_class.new.perform

      expect(blocked_run.reload.status).to eq("queued")
      expect(eligible_run.reload.status).to eq("running")
    end

    it "bulk-skips a blocked owner's backlog so later runnable owners are still reached" do
      stub_const("#{described_class}::MAX_ITERATIONS_PER_PERFORM", 5)

      blocked_project = create_project_with_managed_claude
      blocked_user = blocked_project.created_by
      blocked_user.settings.update!(max_concurrent_runs: 1)
      create(:agent_run, :with_default_runner, :running, project: blocked_project)
      10.times do |i|
        create(:agent_run, :with_default_runner, :queued, project: blocked_project, created_at: (20 - i).minutes.ago)
      end

      eligible_project = create_project_with_managed_claude
      eligible_run = create(:agent_run, :with_default_runner, :queued, project: eligible_project, created_at: 1.minute.ago)

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      described_class.new.perform

      expect(started_ids).to eq([ eligible_run.id ])
    end

    it "force-fails an unclaimable run at the queue head and continues dispatching the rest" do
      project = create_project_with_managed_claude
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 2)

      # Reproduce the production scenario: a bound run whose agent_type drifted
      # out of AgentRun::AGENT_TYPES (written via a validation-bypassing path).
      # It is already bound to a runner, so BindRunner does not overwrite the
      # bad value. Claiming calls update!, which re-validates and raises
      # RecordInvalid — without the rescue this stalls every dispatch tick.
      poisoned = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 3.minutes.ago)
      poisoned.update_columns(agent_type: "bogus_invalid_type", runner_id: create(:runner, user: user).id)
      eligible = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 1.minute.ago)

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      expect { described_class.new.perform }.not_to raise_error

      expect(poisoned.reload.status).to eq("failed")
      expect(poisoned.reload.error_message).to match(/Agent type/i)
      expect(started_ids).to include(eligible.id)
    end

    it "does not start queued runs when user is at capacity" do
      project = create(:project, :with_default_runner, auto_pick_enabled: true)
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 1)
      create(:agent_run, :with_default_runner, :running, project: project)
      queued_run = create(:agent_run, :with_default_runner, :queued, project: project)

      described_class.new.perform

      expect(queued_run.reload.status).to eq("queued")
    end

    it "never exceeds per-user capacity even when starting multiple queued runs" do
      project = create_project_with_managed_claude
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 4, max_parallel_agents_per_project: 10)

      runs = 6.times.map { |i| create(:agent_run, :with_default_runner, :queued, project: project, created_at: (6 - i).minutes.ago) }

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        workflow_handle
      end

      described_class.new.perform

      expect(started_ids.length).to eq(4)
      runs.first(4).each { |r| expect(r.reload.temporal_workflow_id).to be_present }
      runs.last(2).each { |r| expect(r.reload.temporal_workflow_id).to be_nil }
    end

    it "rechecks capacity from DB after each start and respects concurrent external starts" do
      project = create_project_with_managed_claude
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 2)

      run1 = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 3.minutes.ago)
      _run2 = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 2.minutes.ago)
      _run3 = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 1.minute.ago)

      started_ids = []
      allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
        started_ids << input[:agent_run_id]
        if input[:agent_run_id] == run1.id
          create(:agent_run, :with_default_runner, :running, project: project)
        end
        workflow_handle
      end

      described_class.new.perform

      expect(started_ids.length).to eq(1)
    end

    it "does not seed auto-pick work while dequeuing" do
      project = create(:project, :with_default_runner, auto_pick_enabled: true)
      create(:issue, project: project)

      allow(Issues::BulkEnqueueEligible).to receive(:call)

      described_class.new.perform

      expect(Issues::BulkEnqueueEligible).not_to have_received(:call)
    end

    it "starts a queued manual run alongside running auto-pick work" do
      project = create_project_with_managed_claude
      user = project.created_by
      user.settings.update!(max_concurrent_runs: 4, max_parallel_agents_per_project: 4)

      3.times { create(:agent_run, :with_default_runner, :running, project: project, trigger_type: "automatic") }
      manual_run = create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "manual")

      expect(temporal_client).to receive(:start_workflow).with(
        Workflows::AgentExecutionWorkflow,
        hash_including(agent_run_id: manual_run.id),
        hash_including(task_queue: "paid-agent-tasks")
      ).and_return(workflow_handle)

      described_class.new.perform

      expect(manual_run.reload.status).to eq("running")
    end

    it "fails a budget-blocked run without consuming capacity or counting as a failure" do
      blocked_project = create_project_with_managed_claude
      user = blocked_project.created_by
      user.settings.update!(max_concurrent_runs: 2)
      create(:cost_budget, :hard_stop, :daily, project: blocked_project,
        limit_cents: 100, current_usage_cents: 200,
        period_started_at: Time.current.beginning_of_day)

      unblocked_project = create_project_with_managed_claude(account: blocked_project.account, created_by: user)

      blocked_run = create(:agent_run, :with_default_runner, :queued, project: blocked_project, created_at: 2.minutes.ago)
      normal_run = create(:agent_run, :with_default_runner, :queued, project: unblocked_project, created_at: 1.minute.ago)

      expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

      described_class.new.perform

      expect(blocked_run.reload.status).to eq("failed")
      expect(blocked_run.error_message).to include("Budget enforcement")
      expect(normal_run.reload.status).to eq("running")
    end

    context "with RDR-032 dequeue-time eligibility recheck" do
      # Issues are created in their ineligible state BEFORE the queued run
      # so update callbacks (closed/paused label sync, orphan-run
      # cancellation) don't pre-empt the recheck under test.
      it "cancels a queued auto-pick run whose issue carries a skip label and starts the next eligible run" do
        project = create_project_with_managed_claude(auto_pick_enabled: true)
        ineligible_issue = create(:issue, project: project, github_state: "open", labels: [ "planning" ],
          github_number: 1)
        ineligible_run = create(:agent_run, :with_default_runner, :queued, :automatic, project: project,
          issue: ineligible_issue, goal: "create_pr", auto_pick: true, created_at: 2.minutes.ago)

        eligible_issue = create(:issue, project: project, github_state: "open", github_number: 2)
        eligible_run = create(:agent_run, :with_default_runner, :queued, :automatic, project: project,
          issue: eligible_issue, goal: "create_pr", auto_pick: true, created_at: 1.minute.ago)

        started_ids = []
        allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
          started_ids << input[:agent_run_id]
          workflow_handle
        end

        described_class.new.perform

        expect(ineligible_run.reload.status).to eq("cancelled")
        expect(eligible_run.reload.temporal_workflow_id).to be_present
        expect(started_ids).to eq([ eligible_run.id ])
      end

      it "starts a run whose open issue only has an internal Paid state" do # @spec AUTO-PICK-QUEUE-008
        project = create_project_with_managed_claude(auto_pick_enabled: true)
        issue = create(:issue, project: project, github_state: "open", paid_state: "needs_input")
        run = create(:agent_run, :with_default_runner, :queued, :automatic, project: project,
          issue: issue, goal: "create_pr", auto_pick: true)

        expect(temporal_client).to receive(:start_workflow).and_return(workflow_handle)

        described_class.new.perform

        expect(run.reload.temporal_workflow_id).to be_present
      end

      it "cancels a run whose issue is blocked by an open dependency" do
        project = create(:project, :with_default_runner, auto_pick_enabled: true)
        dependent = create(:issue, project: project, github_state: "open")
        blocker = create(:issue, project: project, github_state: "open")
        create(:issue_dependency, issue: dependent, depends_on_issue: blocker)
        run = create(:agent_run, :with_default_runner, :queued, :automatic, project: project,
          issue: dependent, goal: "create_pr", auto_pick: true)

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(run.reload.status).to eq("cancelled")
      end

      it "cancels a run whose issue was closed after seeding" do
        project = create(:project, :with_default_runner, auto_pick_enabled: true)
        issue = create(:issue, project: project, github_state: "closed")
        run = create(:agent_run, :with_default_runner, :queued, :automatic, project: project,
          issue: issue, goal: "create_pr", auto_pick: true)

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(run.reload.status).to eq("cancelled")
      end

      it "starts an eligible auto-pick run unchanged" do
        project = create_project_with_managed_claude(auto_pick_enabled: true)
        issue = create(:issue, project: project, github_state: "open")
        run = create(:agent_run, :with_default_runner, :queued, :automatic, project: project,
          issue: issue, goal: "create_pr", auto_pick: true)

        expect(temporal_client).to receive(:start_workflow).and_return(workflow_handle)

        described_class.new.perform

        expect(run.reload.temporal_workflow_id).to be_present
        expect(run.reload.status).to eq("running")
      end

      it "does not dispatch an operator-prioritized coding retry while its project is paused" do # @spec QUEUE-TIER-009
        project = create(:project, :with_default_runner, auto_pick_enabled: true, paused: true)
        issue = create(:issue, project:, github_state: "open")
        run = create(:agent_run, :with_default_runner, :queued, :automatic, project:, issue:, goal: "create_pr", auto_pick: true,
          operator_coding_priority_requested_at: Time.current)

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(run.reload).to have_attributes(status: "queued", temporal_workflow_id: nil)
      end

      # Delegated-work boundary recheck at dequeue: a bounded authorization
      # that was revoked after the run was queued must not begin a new
      # action, no matter which path queued the run (retries included).
      context "with delegated-work boundary rechecks" do
        def record_current_assessment(work_item)
          assessment_run = create(:agent_run, :with_default_runner, :completed, project: work_item.project, issue: work_item)
          assessment_run.update!(reconciliation: { "assessment" => PartialCloseouts::Assessment.snapshot(
            assessment_run, { "criteria" => [], "gaps" => [] }
          ) })
        end

        def authorize_delegated_review(work_item)
          create(:bounded_delegated_action,
            project: work_item.project,
            issue: work_item,
            action: "review",
            evidence: Automation::DelegatedActionAdmission.admission_evidence(
              work_item: work_item, action: "review", acceptance_refs: [ "AC-1" ], stop_before_phase: "merge",
              action_evidence: {
                failure_classification: "review_requested", attempted_recovery: "review",
                current_checks: [ "assessment" ], budget_evidence: "current"
              }
            ))
        end

        def enable_project_delegation(project)
          FeatureFlags.enable!(:automation_phases, project:)
          FeatureFlags.enable!(:project_delegation, project:)
          project.update!(automation_phase_settings: { "phases" => { "coding" => true } })
          create(:project_delegation_posture, project:, level: "bounded_delivery")
        end

        it "cancels a queued run whose delegated authorization was revoked" do # @spec PROJECT-DELEGATION-004 BOUNDED-PHASE-AUTHORIZATION-004
          project = create(:project, :with_default_runner, auto_pick_enabled: true)
          enable_project_delegation(project)
          pull_request = create(:issue, :pull_request, project: project, github_number: 42,
            github_state: "open", pr_review_phase: "ready")
          record_current_assessment(pull_request)
          authorization = authorize_delegated_review(pull_request)
          run = create(:agent_run, :with_default_runner, :queued, :automatic, project: project, goal: "review",
            issue: nil, source_pull_request_number: 42)
          authorization.update!(status: "revoked")

          expect(temporal_client).not_to receive(:start_workflow)

          described_class.new.perform

          expect(run.reload.status).to eq("cancelled")
          expect(run.reload.error_message).to include("boundary recheck")
          notification = Notification.find_by(source: Automation::DelegatedWorkBoundary::NOTIFICATION_SOURCE)
          expect(notification.metadata).to include("boundary" => "dequeue")
          expect(notification.metadata["reasons"]).to include("authorization_lifecycle")
        end

        it "passes persisted proposed repair evidence into the dequeue recheck" do # @spec BOUNDED-PHASE-AUTHORIZATION-006
          project = create(:project, :with_default_runner, :with_github_installation, auto_pick_enabled: true)
          audit = create(:agent_run, :with_default_runner, :completed, project: project, goal: "layered_verification_audit")
          evidence = { "cycle_evidence" => [ "failed_check" ], "proposed_repair" => "Repair the failed check" }
          run = create(:agent_run, :with_default_runner, :queued, :automatic, project: project, goal: "layered_verification_repair",
            originating_audit_run: audit, external_metadata: { "action_evidence" => evidence })
          blocked_recheck = instance_double(Automation::DelegatedWorkBoundary::Result,
            permitted?: false, boundary: :dequeue, reasons: [ :scope_correspondence ])
          allow(Automation::DelegatedActionAdmission).to receive(:call).and_return(blocked_recheck)

          expect(job.send(:delegated_boundary_blocked?, run)).to be(true)
          expect(Automation::DelegatedActionAdmission).to have_received(:call).with(
            hash_including(goal: "layered_verification_repair", action_evidence: evidence)
          )
        end

        it "cancels a user-triggered PR retry at the same dequeue boundary" do # @spec PROJECT-DELEGATION-004 PROJECT-DELEGATION-005
          project = create(:project, :with_default_runner, auto_pick_enabled: true)
          pull_request = create(:issue, :pull_request, project: project, github_number: 42,
            github_state: "open", pr_review_phase: "ready")
          record_current_assessment(pull_request)
          authorization = authorize_delegated_review(pull_request)
          original = create(:agent_run, :with_default_runner, :failed, :automatic, project: project, goal: "review",
            issue: nil, source_pull_request_number: 42)
          original.retry!(decision_point: "boundary_spec_retry")
          retry_run = create(:agent_run, :with_default_runner, :queued, :manual, project: project, goal: "review",
            issue: nil, source_pull_request_number: 42, external_metadata: {})
          authorization.update!(status: "revoked")

          expect(temporal_client).not_to receive(:start_workflow)

          described_class.new.perform

          expect(retry_run.reload.status).to eq("cancelled")
          expect(retry_run.reload.error_message).to include("boundary recheck")
          notification = Notification.find_by(source: Automation::DelegatedWorkBoundary::NOTIFICATION_SOURCE)
          expect(notification.metadata).to include("boundary" => "dequeue")
        end

        it "starts a queued run whose delegated authorization is still current" do # @spec PROJECT-DELEGATION-004
          project = create_project_with_managed_claude(:with_github_installation, auto_pick_enabled: true)
          enable_project_delegation(project)
          pull_request = create(:issue, :pull_request, project: project, github_number: 42,
            github_state: "open", pr_review_phase: "ready")
          record_current_assessment(pull_request)
          authorize_delegated_review(pull_request)
          run = create(:agent_run, :with_default_runner, :queued, :automatic, project: project, goal: "review",
            issue: nil, source_pull_request_number: 42)

          expect(temporal_client).to receive(:start_workflow).and_return(workflow_handle)

          described_class.new.perform

          expect(run.reload.temporal_workflow_id).to be_present
          expect(run.reload.status).to eq("running")
        end
      end

      # @spec EXEC-DISABLE-002
      it "parks queued runs when a global execution disable is enabled" do
        run = create(:agent_run, :with_default_runner, :queued)
        create(:execution_control, :global, :enabled, reason: "Global maintenance")

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(run.reload.status).to eq("paused")
        expect(run.external_metadata.dig("execution_control", "scope")).to eq("global")
      end

      # @spec EXEC-DISABLE-002
      it "parks queued runs when a project execution disable is enabled" do
        project = create(:project, :with_default_runner)
        run = create(:agent_run, :with_default_runner, :queued, project: project)
        create(:execution_control, :project_scope, :enabled, project: project, reason: "Project maintenance")

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(run.reload.status).to eq("paused")
        expect(run.external_metadata.dig("execution_control", "scope")).to eq("project")
      end

      # @spec EXEC-DISABLE-002
      it "parks a runner-unbound queued run before admission so it skips host/runner binding entirely" do
        project = create(:project, :with_default_runner)
        issue = create(:issue, project: project, github_state: "open")
        run = create(:agent_run, :with_default_runner, :queued, :automatic, project: project, issue: issue, goal: "create_pr", auto_pick: true)
        create(:execution_control, :project_scope, :enabled, project: project, reason: "Project maintenance")

        expect(Containers::BackendScheduler).not_to receive(:call)
        expect(AgentRuns::BindRunner).not_to receive(:call)

        described_class.new.perform

        run.reload
        expect(run.status).to eq("paused")
        expect(run.runner_id).to be_nil
      end

      # @spec EXEC-DISABLE-003
      it "reroutes a pinned run when only the pinned runner has an execution disable" do
        project = create(:project, :with_default_runner)
        user = project.created_by
        disabled_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        fallback_runner = create(:runner, user: user, runner_key: "codex")
        create(:runner_credential, account: project.account, created_by: user,
          runner_key: "codex", token: file_fixture("codex_auth_valid.json").read)
        run = create(:agent_run, :queued, project: project, runner: disabled_runner)
        create(:execution_control, :runner_scope, :enabled, runner: disabled_runner, reason: "Runner maintenance")

        expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

        described_class.new.perform

        run.reload
        expect(run.runner_id).to eq(fallback_runner.id)
        expect(run.status).to eq("running")
        expect(run.temporal_workflow_id).to be_present
        expect(run.external_metadata).not_to have_key("execution_control")
      end

      it "does not recheck a manual run even if its issue is ineligible" do
        project = create_project_with_managed_claude
        issue = create(:issue, project: project, github_state: "open", labels: [ "planning" ])
        run = create(:agent_run, :with_default_runner, :queued, :manual, project: project,
          issue: issue, goal: "create_pr")

        expect(temporal_client).to receive(:start_workflow).and_return(workflow_handle)

        described_class.new.perform

        expect(run.reload.status).to eq("running")
        expect(run.reload.temporal_workflow_id).to be_present
      end
    end

    context "when GitHub circuit is open" do
      it "skips dispatching entirely" do
        create(:github_health_state, :circuit_open)
        create(:agent_run, :with_default_runner, :queued)
        allow(Rails.logger).to receive(:info)

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(Rails.logger).to have_received(:info).with(hash_including(
          message: "process_run_queue.skipped_github_unavailable",
          reason: "circuit_open"
        ))
      end

      it "attempts circuit recovery when timeout has elapsed" do
        state = create(:github_health_state, circuit_state: "open",
          circuit_opened_at: 10.minutes.ago, failure_count: 5)
        create(:agent_run, :with_default_runner, :queued, project: create_project_with_managed_claude)

        expect(temporal_client).to receive(:start_workflow).and_return(workflow_handle)

        described_class.new.perform

        expect(state.reload.circuit_state).to eq("half_open")
      end
    end

    context "when GitHub is rate limited" do
      let(:reset_at) { 30.minutes.from_now }
      let(:blocked_project) { create(:project, :with_default_runner) }
      let(:runnable_project) { create_project_with_managed_claude }
      let!(:blocked_run) { create(:agent_run, :with_default_runner, :queued, project: blocked_project, created_at: 2.minutes.ago) }
      let!(:runnable_run) { create(:agent_run, :with_default_runner, :queued, project: runnable_project, created_at: 1.minute.ago) }

      before do
        create(:github_health_state, endpoint: blocked_project.github_health_endpoint, rate_limited_until: reset_at)
        allow(Rails.logger).to receive(:info)
      end

      it "skips only runs for projects using the rate-limited credential" do
        expect(temporal_client).to receive(:start_workflow).with(
          Workflows::AgentExecutionWorkflow,
          hash_including(agent_run_id: runnable_run.id),
          hash_including(task_queue: "paid-agent-tasks")
        ).and_return(workflow_handle)

        described_class.new.perform

        expect(Rails.logger).to have_received(:info).with(hash_including(
          message: "process_run_queue.skipped_github_unavailable",
          project_id: blocked_project.id,
          reason: "rate_limited",
          available_at: reset_at.iso8601
        ))
        expect(blocked_run.reload.status).to eq("queued")
        expect(runnable_run.reload.temporal_workflow_id).to be_present
      end

      it "resumes dispatching once the rate-limit window has elapsed" do
        project = create_project_with_managed_claude
        create(:github_health_state, endpoint: project.github_health_endpoint, rate_limited_until: 1.minute.ago)
        create(:agent_run, :with_default_runner, :queued, project: project)

        expect(temporal_client).to receive(:start_workflow).and_return(workflow_handle)

        described_class.new.perform
      end
    end

    it "includes workflow input fields from the agent run" do
      issue = create(:issue, project: create_project_with_managed_claude)
      queued_run = create(:agent_run, :with_default_runner, :queued,
        project: issue.project,
        issue: issue,
        custom_prompt: "Fix the bug",
        source_pull_request_number: 42)
      stub_policy_decision(remote_backend_decision)

      expect(temporal_client).to receive(:start_workflow).with(
        Workflows::AgentExecutionWorkflow,
        hash_including(
          project_id: queued_run.project_id,
          agent_run_id: queued_run.id,
          issue_id: issue.id,
          custom_prompt: "Fix the bug",
          source_pull_request_number: 42
        ),
        anything
      ).and_return(workflow_handle)

      described_class.new.perform
    end

    context "when runner preflight fails" do
      def create_managed_codex_runner(user:)
        create(:runner, user: user, runner_key: "codex").tap do |runner|
          create(:runner_credential, account: user.account, created_by: user, runner_key: "codex",
            token: file_fixture("codex_auth_valid.json").read)
        end
      end

      it "skips the run when the runner circuit is open" do
        project = create_project_with_managed_claude
        user = project.created_by
        runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        create(:runner_state, :circuit_open, user: user, runner_name: runner.state_key)
        queued_run = create(:agent_run, :with_default_runner, :queued, project: project, runner: runner)
        allow(Rails.logger).to receive(:info)

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(queued_run.reload.status).to eq("queued")
        expect(Rails.logger).to have_received(:info).with(hash_including(
          message: "process_run_queue.preflight_skip",
          reason: "circuit_open"
        ))
      end

      it "skips the run when the runner is rate limited" do
        project = create_project_with_managed_claude
        user = project.created_by
        runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        create(:runner_state, :rate_limited, user: user, runner_name: runner.state_key)
        queued_run = create(:agent_run, :with_default_runner, :queued, project: project, runner: runner)
        allow(Rails.logger).to receive(:info)

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(queued_run.reload.status).to eq("queued")
        expect(Rails.logger).to have_received(:info).with(hash_including(
          message: "process_run_queue.preflight_skip",
          reason: "rate_limited"
        ))
      end

      it "falls back to a healthy runner when an API-key runner has no secret" do
        project = create_project_with_managed_claude
        user = project.created_by
        provider_api_key = create(:provider_api_key, user: user)
        runner = create(:runner, user: user, runner_key: "cursor", auth_type: "api_key", provider_api_key: provider_api_key)
        claude_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        queued_run = create(:agent_run, :with_default_runner, :queued, project: project, runner: runner)
        allow(Rails.logger).to receive(:info)

        allow(Runners::PreflightCheck).to receive(:call).and_call_original
        allow(Runners::PreflightCheck).to receive(:call)
          .with(hash_including(runner: runner, user: user))
          .and_return(Runners::PreflightCheck::Result.new(pass?: false, reason: "missing_api_key", runner_id: runner.id))

        expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

        described_class.new.perform

        queued_run.reload
        expect(queued_run.runner_id).to eq(claude_runner.id)
        expect(queued_run.temporal_workflow_id).to be_present
        expect(Rails.logger).to have_received(:info).with(hash_including(
          message: "process_run_queue.preflight_skip",
          reason: "missing_api_key"
        ))
      end

      it "starts a run from another project when one runner fails preflight" do
        blocked_project = create_project_with_managed_claude
        blocked_user = blocked_project.created_by
        blocked_runner = blocked_user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        create(:runner_state, :circuit_open, user: blocked_user, runner_name: blocked_runner.state_key)
        blocked_run = create(:agent_run, :with_default_runner, :queued, project: blocked_project, runner: blocked_runner, created_at: 2.minutes.ago)

        other_project = create_project_with_managed_claude
        other_run = create(:agent_run, :queued, project: other_project, created_at: 1.minute.ago)

        expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

        described_class.new.perform

        expect(blocked_run.reload.status).to eq("queued")
        expect(other_run.reload.status).to eq("running")
        expect(other_run.reload.temporal_workflow_id).to be_present
      end

      it "bulk-skips runs with the same failed runner without repeated preflight checks" do
        stub_const("#{described_class}::MAX_ITERATIONS_PER_PERFORM", 5)

        project = create_project_with_managed_claude
        user = project.created_by
        user.settings.update!(max_concurrent_runs: 10)
        runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        create(:runner_state, :circuit_open, user: user, runner_name: runner.state_key)

        10.times { |i| create(:agent_run, :with_default_runner, :queued, project: project, runner: runner, created_at: (20 - i).minutes.ago) }

        allow(Runners::PreflightCheck).to receive(:call).and_call_original

        described_class.new.perform

        expect(Runners::PreflightCheck).to have_received(:call).once
      end

      it "reroutes a pinned run to a healthy alternative when its runner is rate limited" do
        project = create_project_with_managed_claude
        user = project.created_by
        claude_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        create(:runner_state, :rate_limited, user: user, runner_name: claude_runner.state_key)
        codex_runner = create_managed_codex_runner(user: user)
        queued_run = create(:agent_run, :queued, project: project, runner: claude_runner)

        expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

        described_class.new.perform

        queued_run.reload
        expect(queued_run.status).to eq("running")
        expect(queued_run.runner_id).to eq(codex_runner.id)
        expect(queued_run.agent_type).to eq("codex")
        expect(queued_run.temporal_workflow_id).to be_present
        expect(queued_run.runner_switches).to eq(1)
      end

      it "reroutes a manually pinned run when its runner circuit is open" do
        project = create_project_with_managed_claude
        user = project.created_by
        claude_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        create(:runner_state, :circuit_open, user: user, runner_name: claude_runner.state_key)
        codex_runner = create_managed_codex_runner(user: user)
        queued_run = create(:agent_run, :queued, project: project, runner: claude_runner, trigger_type: "manual")

        expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

        described_class.new.perform

        expect(queued_run.reload.runner_id).to eq(codex_runner.id)
      end

      it "restores the pin and keeps the run queued when no healthy alternative exists" do
        project = create_project_with_managed_claude
        user = project.created_by
        runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        create(:runner_state, :rate_limited, user: user, runner_name: runner.state_key)
        queued_run = create(:agent_run, :with_default_runner, :queued, project: project, runner: runner)

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        queued_run.reload
        expect(queued_run.status).to eq("queued")
        expect(queued_run.runner_id).to eq(runner.id)
      end

      # @spec INFRA-SPEND-002
      it "parks the run when the runner spend threshold is exceeded and no alternative exists" do
        project = create_project_with_managed_claude
        user = project.created_by
        runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        user.runners.kept_only.where.not(id: runner.id).update_all(enabled_for_agent_runs: false)
        queued_run = create(:agent_run, :with_default_runner, :queued, project: project, runner: runner)
        allow(Rails.logger).to receive(:info)
        available_at = Time.utc(2026, 8, 23, 13, 0, 0)

        allow(Capacity::InfrastructureSpendGuard).to receive(:call).and_call_original
        allow(Capacity::InfrastructureSpendGuard).to receive(:call)
          .with(hash_including(runner: runner, agent_run: queued_run))
          .and_return(runner_spend_denied_result(available_at: available_at))
        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        queued_run.reload
        expect(queued_run.status).to eq("rate_limited")
        expect(queued_run.rate_limited_until).to eq(available_at)
        expect(queued_run.external_metadata["capacity_park_reason"]).to eq("runner_infra_spend_hourly_limit_exceeded")
        expect_runner_spend_skip_log(reason: "runner_infra_spend_hourly_limit_exceeded")
      end

      # @spec INFRA-SPEND-002
      # @spec INFRA-SPEND-003
      it "applies runner spend enforcement after late binding an auto-pick run" do
        project = create_project_with_managed_claude
        user = project.created_by
        runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        user.runners.kept_only.where.not(id: runner.id).update_all(enabled_for_agent_runs: false)
        queued_run = create(:agent_run, :with_default_runner, :queued, project: project, runner: nil, agent_type: "claude_code")
        allow(Rails.logger).to receive(:info)
        available_at = Time.utc(2026, 8, 23, 13, 0, 0)

        allow(Capacity::InfrastructureSpendGuard).to receive(:call).and_call_original
        allow(Capacity::InfrastructureSpendGuard).to receive(:call)
          .with(hash_including(runner: runner, agent_run: queued_run))
          .and_return(runner_spend_denied_result(available_at: available_at))
        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        queued_run.reload
        expect(queued_run.runner_id).to be_nil
        expect(queued_run.status).to eq("rate_limited")
        expect(queued_run.rate_limited_until).to eq(available_at)
        expect(queued_run.external_metadata["capacity_park_reason"]).to eq("runner_infra_spend_hourly_limit_exceeded")
        expect_runner_spend_skip_log(reason: "runner_infra_spend_hourly_limit_exceeded")
      end

      # @spec RUNNER-SCHED-005, RUNNER-SCHED-008 — pinned runs blocked by a
      # time-window restriction must be rerouted (or parked), not dispatched.
      context "when a pinned runner is blocked by a time-window restriction" do
        def block_config(start_h, end_h)
          { "mode" => "block", "timezone" => "UTC",
            "windows" => [ { "start_hour" => start_h, "end_hour" => end_h } ] }
        end

        it "reroutes a pinned run to a healthy alternative inside a block window" do
          project = create_project_with_managed_claude
          user = project.created_by
          claude_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
          claude_runner.update_columns(time_restrictions: block_config(1, 4))
          codex_runner = create_managed_codex_runner(user: user)
          queued_run = create(:agent_run, :queued, project: project, runner: claude_runner)

          expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

          travel_to Time.utc(2026, 1, 1, 2, 0) do
            described_class.new.perform
          end

          queued_run.reload
          expect(queued_run.runner_id).to eq(codex_runner.id)
          expect(queued_run.temporal_workflow_id).to be_present
        end

        it "parks the run when every alternative is also time-window-blocked" do
          project = create_project_with_managed_claude
          user = project.created_by
          claude_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
          claude_runner.update_columns(time_restrictions: block_config(1, 4))
          codex_runner = create_managed_codex_runner(user: user)
          codex_runner.update_columns(time_restrictions: block_config(1, 6))
          queued_run = create(:agent_run, :with_default_runner, :queued, project: project, runner: claude_runner)

          expect(temporal_client).not_to receive(:start_workflow)

          travel_to Time.utc(2026, 1, 1, 2, 0) do
            described_class.new.perform
          end

          queued_run.reload
          expect(queued_run.status).to eq("rate_limited")
          expect(queued_run.rate_limited_until).to eq(Time.utc(2026, 1, 1, 4, 0, 0))
        end

        it "parks the run even when the pinned runner is the only eligible runner" do
          project = create_project_with_managed_claude
          user = project.created_by
          claude_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
          claude_runner.update_columns(time_restrictions: block_config(1, 4))
          # Disable every other runner so claude is the only eligible one. Uses
          # update_columns to bypass the "last runner" validation.
          user.runners.kept_only.where.not(id: claude_runner.id).each do |r|
            r.update_columns(enabled_for_agent_runs: false)
          end
          queued_run = create(:agent_run, :with_default_runner, :queued, project: project, runner: claude_runner)

          expect(temporal_client).not_to receive(:start_workflow)

          travel_to Time.utc(2026, 1, 1, 2, 0) do
            described_class.new.perform
          end

          queued_run.reload
          expect(queued_run.status).to eq("rate_limited")
          expect(queued_run.rate_limited_until).to eq(Time.utc(2026, 1, 1, 4, 0, 0))
        end

        it "caches the park decision so TimeWindowPark is bounded by reroute context count" do
          stub_const("#{described_class}::MAX_ITERATIONS_PER_PERFORM", 8)

          project = create_project_with_managed_claude
          user = project.created_by
          user.settings.update!(max_concurrent_runs: 10)
          claude_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
          claude_runner.update_columns(time_restrictions: block_config(1, 4))
          codex_runner = create_managed_codex_runner(user: user)
          codex_runner.update_columns(time_restrictions: block_config(1, 4))

          3.times { |i| create(:agent_run, :with_default_runner, :queued, project: project, runner: claude_runner, created_at: (10 - i).minutes.ago) }

          allow(Runners::TimeWindowPark).to receive(:call).and_call_original

          travel_to Time.utc(2026, 1, 1, 2, 0) do
            described_class.new.perform
          end

          # Two distinct reroute contexts arise (claude pin, then codex after the
          # two-step reroute), so TimeWindowPark is evaluated at most twice — not
          # once per run. The third run reuses the cached park decision.
          expect(Runners::TimeWindowPark).to have_received(:call).at_most(:twice)
          expect(AgentRun.where(status: "rate_limited").count).to eq(3)
        end
      end

      it "caches reroute resolution so BindRunner is called once per blocked runner context" do
        stub_const("#{described_class}::MAX_ITERATIONS_PER_PERFORM", 5)

        project = create_project_with_managed_claude
        user = project.created_by
        user.settings.update!(max_concurrent_runs: 10)
        claude_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        create(:runner_state, :rate_limited, user: user, runner_name: claude_runner.state_key)
        codex_runner = create_managed_codex_runner(user: user)

        3.times { |i| create(:agent_run, :with_default_runner, :queued, project: project, runner: claude_runner, created_at: (10 - i).minutes.ago) }

        allow(AgentRuns::BindRunner).to receive(:call).and_call_original

        described_class.new.perform

        expect(AgentRuns::BindRunner).to have_received(:call).once
        expect(AgentRun.where(runner_id: codex_runner.id).count).to eq(3)
      end

      # @spec MODEL-POLICY-024
      it "retains ZDR when a blocked runner parks the run" do
        project = create(:project, :with_default_runner)
        runner = project.created_by.runners.find_by!(runner_key: "claude", auth_type: "subscription")
        runner.update!(zero_data_retention: true)
        run = create(:agent_run, :queued, project:, runner:)
        job = described_class.new
        allow(AgentRuns::BindRunner).to receive(:call).and_return(nil)

        job.send(:reroute_unavailable_runner, run, Set[runner.id], Set.new, {}, available_at: 1.hour.from_now)

        expect(run.reload.status).to eq("rate_limited")
        expect(run.external_metadata["zdr_required"]).to be(true)
      end

      it "snapshots ZDR before applying a cached reroute" do
        stub_const("#{described_class}::MAX_ITERATIONS_PER_PERFORM", 5)

        project = create_project_with_managed_claude
        user = project.created_by
        user.settings.update!(max_concurrent_runs: 10)
        original_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        original_runner.update!(zero_data_retention: true)
        create(:runner_state, :rate_limited, user: user, runner_name: original_runner.state_key)
        fallback_runner = create(:runner, :api_key, user: user, runner_key: "opencode",
          provider_api_key: create(:provider_api_key, user: user, api_service_type: "openrouter"),
          config: { "opencode" => { "api_provider" => "openrouter", "model" => "openai/gpt-oss-20b" } })
        runs = 2.times.map do |index|
          create(:agent_run, :with_default_runner, :queued, project: project, runner: original_runner,
            created_at: (2 - index).minutes.ago)
        end

        described_class.new.perform

        expect(runs.map { |run| run.reload.runner_id }).to all(eq(fallback_runner.id))
        expect(runs.map { |run| run.external_metadata["zdr_required"] }).to all(be(true))
      end

      it "does not reuse a cached reroute across projects with different resolver context" do
        owner = create(:user, :owner)
        account = owner.account
        first_project = create_project_with_managed_claude(account: account, created_by: owner,
          model_preferences: { "preferred_agent_type" => "codex" })
        second_project = create_project_with_managed_claude(account: account, created_by: owner,
          model_preferences: { "preferred_agent_type" => "cursor" })
        claude_runner = owner.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        create(:runner_state, :rate_limited, user: owner, runner_name: claude_runner.state_key)
        codex_runner = create_managed_codex_runner(user: owner)
        cursor_runner = create(:runner, user: owner, runner_key: "cursor")
        codex_run = create(:agent_run, :with_default_runner, :queued, project: first_project, runner: claude_runner, created_at: 2.minutes.ago)
        cursor_run = create(:agent_run, :with_default_runner, :queued, project: second_project, runner: claude_runner, created_at: 1.minute.ago)

        allow(AgentRuns::BindRunner).to receive(:call).and_call_original

        described_class.new.perform

        expect(AgentRuns::BindRunner).to have_received(:call).twice
        expect(codex_run.reload.runner_id).to eq(codex_runner.id)
        expect(cursor_run.reload.runner_id).to eq(cursor_runner.id)
      end

      it "logs runner switch in audit trail when rerouting" do
        project = create_project_with_managed_claude
        user = project.created_by
        claude_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        create(:runner_state, :rate_limited, user: user, runner_name: claude_runner.state_key)
        create_managed_codex_runner(user: user)
        queued_run = create(:agent_run, :queued, project: project, runner: claude_runner)

        expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

        described_class.new.perform

        queued_run.reload
        log_entry = queued_run.agent_run_logs.find { |l| l.content.include?("Runner fallback") }
        expect(log_entry).to be_present
        expect(log_entry.content).to include("dispatch_reroute")
        expect(queued_run.runner_switches).to eq(1)
      end

      it "skips reroute audit logging when a routing key cannot be resolved" do
        stub_const("#{described_class}::MAX_ITERATIONS_PER_PERFORM", 5)

        project = create_project_with_managed_claude
        user = project.created_by
        claude_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        create(:runner_state, :rate_limited, user: user, runner_name: claude_runner.state_key)
        create_managed_codex_runner(user: user)
        first_run = create(:agent_run, :queued, project: project, runner: claude_runner, created_at: 2.minutes.ago)
        second_run = create(:agent_run, :queued, project: project, runner: claude_runner, created_at: 1.minute.ago)
        job = described_class.new

        allow(job).to receive(:runner_routing_key).and_call_original
        allow(job).to receive(:runner_routing_key).with(claude_runner.id).and_return(nil)

        job.perform

        expect(first_run.reload.runner_switches).to eq(0)
        expect(second_run.reload.runner_switches).to eq(0)
        expect(first_run.agent_run_logs.none? { |log| log.content.include?("dispatch_reroute") }).to be(true)
        expect(second_run.agent_run_logs.none? { |log| log.content.include?("dispatch_reroute") }).to be(true)
      end
    end

    # @spec RUNNER-SCHED-008 — runner-agnostic (auto-pick) runs whose every
    # eligible runner is time-window-blocked are parked until a window opens.
    context "when all runners are time-window-blocked for an auto-pick run" do
      it "parks an unbound run until the earliest window opens" do
        project = create(:project, :with_default_runner)
        create(:runner_credential, account: project.account, created_by: project.created_by,
          runner_key: "claude", token: file_fixture("claude_credentials_valid.json").read)
        user = project.created_by
        claude_runner = user.runners.kept_only.find_by!(runner_key: "claude", auth_type: "subscription")
        claude_runner.update_columns(time_restrictions: {
          "mode" => "block", "timezone" => "UTC",
          "windows" => [ { "start_hour" => 1, "end_hour" => 4 } ]
        })
        # An auto-pick run has no runner pinned (runner_id nil).
        queued_run = create(:agent_run, :with_default_runner, :queued, project: project, runner: nil, agent_type: "claude_code")

        expect(temporal_client).not_to receive(:start_workflow)

        travel_to Time.utc(2026, 1, 1, 2, 0) do
          described_class.new.perform
        end

        queued_run.reload
        expect(queued_run.status).to eq("rate_limited")
        expect(queued_run.rate_limited_until).to eq(Time.utc(2026, 1, 1, 4, 0, 0))
      end
    end

    context "when account create_pr concurrency cap is configured" do
      it "does not start create_pr runs when account is at the create_pr cap" do
        project = create(:project, :with_default_runner)
        create(:tenant_setting, account: project.account, max_concurrent_create_pr_runs: 2)

        create(:agent_run, :with_default_runner, :running, project: project, goal: "create_pr")
        create(:agent_run, :with_default_runner, :running, project: project, goal: "create_pr")
        queued_run = create(:agent_run, :with_default_runner, :queued, project: project, goal: "create_pr")

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(queued_run.reload.status).to eq("queued")
      end

      it "still starts non-create_pr runs when create_pr cap is reached" do
        project = create_project_with_managed_claude
        create(:tenant_setting, account: project.account, max_concurrent_create_pr_runs: 1)

        create(:agent_run, :with_default_runner, :running, project: project, goal: "create_pr")
        create_pr_run = create(:agent_run, :with_default_runner, :queued, project: project, goal: "create_pr", created_at: 2.minutes.ago)
        other_run = create(:agent_run, :with_default_runner, :queued, project: project, goal: "create_issue", created_at: 1.minute.ago)

        expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

        described_class.new.perform

        expect(create_pr_run.reload.status).to eq("queued")
        expect(other_run.reload.temporal_workflow_id).to be_present
      end

      it "starts create_pr runs for accounts with available capacity" do
        capped_project = create_project_with_managed_claude
        create(:tenant_setting, account: capped_project.account, max_concurrent_create_pr_runs: 1)
        create(:agent_run, :with_default_runner, :running, project: capped_project, goal: "create_pr")
        capped_run = create(:agent_run, :with_default_runner, :queued, project: capped_project, goal: "create_pr", created_at: 2.minutes.ago)

        open_project = create_project_with_managed_claude
        open_run = create(:agent_run, :with_default_runner, :queued, project: open_project, goal: "create_pr", created_at: 1.minute.ago)

        expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

        described_class.new.perform

        expect(capped_run.reload.status).to eq("queued")
        expect(open_run.reload.temporal_workflow_id).to be_present
      end
    end

    context "when the dispatch circuit breaker is open for an account" do
      it "blocks all queued runs for that account in a single pass" do
        account = create(:account)
        project = create(:project, :with_default_runner, account: account)
        create(:dispatch_circuit_breaker, :open, account: account)
        runs = Array.new(3) { create(:agent_run, :with_default_runner, :queued, project: project) }

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(runs.map { |run| run.reload.status }).to all(eq("queued"))
      end

      it "does not starve other accounts when a halted account has a deep backlog" do
        stub_const("#{described_class}::MAX_ITERATIONS_PER_PERFORM", 4)

        halted_account = create(:account)
        halted_project = create_project_with_managed_claude(account: halted_account)
        create(:dispatch_circuit_breaker, :open, account: halted_account)
        # More halted-account runs than the iteration budget so only the peek
        # exclusion (not in-memory skipping) lets the other account through.
        Array.new(5) { |i| create(:agent_run, :with_default_runner, :queued, project: halted_project, created_at: (20 - i).minutes.ago) }

        open_account = create(:account)
        open_project = create_project_with_managed_claude(account: open_account)
        open_run = create(:agent_run, :with_default_runner, :queued, project: open_project, created_at: 1.minute.ago)

        expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

        described_class.new.perform

        expect(open_run.reload.temporal_workflow_id).to be_present
      end
    end

    context "when the dispatch circuit breaker is half_open for an account" do
      it "allows a single probe run and blocks the rest until the interval elapses" do
        account = create(:account)
        project = create_project_with_managed_claude(account: account)
        create(:dispatch_circuit_breaker, :half_open, account: account, last_probe_at: nil)
        probe_run = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 2.minutes.ago)
        blocked_run = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 1.minute.ago)

        expect(temporal_client).to receive(:start_workflow).once.and_return(workflow_handle)

        described_class.new.perform

        expect(probe_run.reload.temporal_workflow_id).to be_present
        expect(blocked_run.reload.status).to eq("queued")
      end

      it "stamps the dispatched probe run id on the breaker so only its outcome counts" do
        account = create(:account)
        project = create_project_with_managed_claude(account: account)
        breaker = create(:dispatch_circuit_breaker, :half_open, account: account, last_probe_at: nil)
        probe_run = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 2.minutes.ago)

        allow(temporal_client).to receive(:start_workflow).and_return(workflow_handle)

        described_class.new.perform

        expect(breaker.reload.last_probe_run_id).to eq(probe_run.id)
      end

      it "does not stamp the probe when the workflow start fails" do
        account = create(:account)
        project = create_project_with_managed_claude(account: account)
        breaker = create(:dispatch_circuit_breaker, :half_open, account: account, last_probe_at: nil)
        probe_run = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 2.minutes.ago)

      allow(temporal_client).to receive(:start_workflow).and_raise(StandardError, "Connection refused")

      described_class.new.perform

      expect(probe_run.reload.status).to eq("queued")
      expect(probe_run.reload.temporal_workflow_id).to be_present
      # The probe never actually dispatched, so the breaker must stay
      # probeable instead of blocking recovery for the probe interval.
      expect(breaker.reload.last_probe_run_id).to be_nil
      expect(breaker.reload.last_probe_at).to be_nil
      end

      it "does not stamp the probe when the claim is lost before dispatch" do
        account = create(:account)
        project = create(:project, :with_default_runner, account: account)
        breaker = create(:dispatch_circuit_breaker, :half_open, account: account, last_probe_at: nil)
        lost_run = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 2.minutes.ago)

        # Another process wins the claim between peek and claim.
        allow(AgentRun).to receive(:claim_next_queued_run).and_return(nil)

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(lost_run.reload.status).to eq("queued")
        expect(breaker.reload.last_probe_run_id).to be_nil
        expect(breaker.reload.last_probe_at).to be_nil
      end

      it "keeps the breaker probeable so the next run retries when a probe start fails" do
        account = create(:account)
        project = create_project_with_managed_claude(account: account)
        breaker = create(:dispatch_circuit_breaker, :half_open, account: account, last_probe_at: nil)
        failed_probe = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 3.minutes.ago)
        retry_run = create(:agent_run, :with_default_runner, :queued, project: project, created_at: 2.minutes.ago)

        allow(temporal_client).to receive(:start_workflow) do |_wf, input, **_opts|
          raise StandardError, "Connection refused" if input[:agent_run_id] == failed_probe.id

          workflow_handle
        end

        described_class.new.perform

        expect(failed_probe.reload.status).to eq("queued")
        expect(failed_probe.reload.temporal_workflow_id).to be_present
        # The failed probe was not stamped, so the next run in the same pass
        # is treated as a fresh probe and the breaker records it on dispatch.
        expect(breaker.reload.last_probe_run_id).to eq(retry_run.id)
        expect(retry_run.reload.temporal_workflow_id).to be_present
      end
    end

    context "with Capacity::Policy gating" do
      # @spec CONTAINER-RUNTIME-090
      %w[memory sampling].each do |failure|
        %w[local elguapo].each do |blocked_host|
          context "with #{blocked_host} #{failure} policy failure" do
            let(:project) { create(:project, :with_default_runner) }
            let(:blocked) { create_host_selected_run(project: project, host: blocked_host, created_at: 2.minutes.ago) }
            let(:healthy_host) { blocked_host == "local" ? "elguapo" : "local" }
            let(:eligible) { create_host_selected_run(project: project, host: healthy_host, created_at: 1.minute.ago) }

            before do
              stub_multi_host_registry(build_host_registry(fallback_policy: "disabled"))
              project.created_by.settings.update!(run_concurrency_mode: "auto",
                max_concurrent_runs: 10, max_parallel_agents_per_project: 10)
              blocked
              eligible
              denied_policy = failure == "memory" ? capacity_blocked_decision : sampling_budget_blocked_decision
              healthy_policy = local_auto_decision
              allow(Capacity::DockerSnapshot).to receive(:call) { |backend:| backend.identifier }
              allow(Capacity::Policy).to receive(:call) do |snapshot:, ci:|
                snapshot == blocked_host ? denied_policy : healthy_policy
              end
              allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
                auto_mode_snapshot.merge(effective_agent_budget_bytes: 16.gigabytes)
              )
            end

            it "dispatches only the healthy host and caches each policy" do
              described_class.new.perform

              expect(blocked.reload.temporal_workflow_id).to be_nil
              expect(eligible.reload.temporal_workflow_id).to be_present
              event = ExecutionAuditEvent.for_agent_run(blocked).by_event_name("execution.rejected").last
              expect(event.backend).to eq(blocked_host)
              expect(event.metadata).to include("reason" => "insufficient_docker_capacity")
              expect(Capacity::DockerSnapshot).to have_received(:call).with(backend: Containers.backend_for(blocked_host)).once
              expect(Capacity::DockerSnapshot).to have_received(:call).with(backend: Containers.backend_for(healthy_host)).once
            end
          end
        end
      end

      # @spec CONTAINER-RUNTIME-090
      %w[first_healthy capacity_aware].each do |fallback|
        context "with #{fallback} policy fallback" do
          let(:project) { create(:project, :with_default_runner) }
          let(:queued) { create_preferred_host_run(project: project, host: "local", fallback: fallback) }

          before do
            stub_multi_host_registry(build_host_registry(fallback_policy: fallback))
            project.created_by.settings.update!(run_concurrency_mode: "auto",
              max_concurrent_runs: 10, max_parallel_agents_per_project: 10)
            queued
            denied_policy = sampling_budget_blocked_decision
            healthy_policy = local_auto_decision
            allow(Capacity::DockerSnapshot).to receive(:call) { |backend:| backend.identifier }
            allow(Capacity::Policy).to receive(:call) do |snapshot:, ci:|
              snapshot == "local" ? denied_policy : healthy_policy
            end
            allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
              auto_mode_snapshot.merge(effective_agent_budget_bytes: 16.gigabytes)
            )
          end

          it "preserves host safety without downgrading the healthy host" do
            described_class.new.perform

            expect(queued.reload.temporal_workflow_id).to be_present
            expect(queued.external_metadata["planned_container_host"]).not_to eq("local")
            expect(queued.external_metadata.dig("host_placement_decision", "decision_mode")).to eq(fallback)
            expect(Capacity::DockerSnapshot).to have_received(:call).with(backend: Containers.backend_for("local")).once
          end

          if fallback == "capacity_aware"
            it "retains the denied host when missing remote metrics trigger manual fallback" do
              allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(available: false, reason: "docker_unavailable")

              described_class.new.perform

              expect(queued.reload.temporal_workflow_id).to be_present
              expect(queued.external_metadata["planned_container_host"]).not_to eq("local")
              expect(queued.external_metadata.dig("host_placement_decision", "decision_mode")).to eq("capacity_aware_fallback")
            end

            it "keeps a policy downgrade local to the measured host" do
              manual_policy = remote_backend_decision
              healthy_policy = local_auto_decision
              allow(Capacity::DockerSnapshot).to receive(:call) { |backend:| backend.identifier }
              allow(Capacity::Policy).to receive(:call) do |snapshot:, ci:|
                snapshot == "local" ? manual_policy : healthy_policy
              end

              described_class.new.perform

              expect(queued.reload.temporal_workflow_id).to be_present
              expect(queued.external_metadata["planned_container_host"]).not_to eq("local")
              expect(queued.external_metadata.dig("host_placement_decision", "decision_mode")).to eq("capacity_aware")
            end

            # @spec CONTAINER-RUNTIME-090
            it "keeps the measured memory ceiling when a remote host is policy-limited" do
              registry_bundle = build_host_registry(fallback_policy: "capacity_aware")
              stub_multi_host_registry(registry_bundle)
              queued.update!(external_metadata: {
                "container_host_selection" => { "preferred_host" => "elguapo", "fallback" => "capacity_aware" }
              })
              stub_policy_limited_remote_memory

              expect(temporal_client).not_to receive(:start_workflow)

              described_class.new.perform

              expect(queued.reload.status).to eq("queued")
              event = ExecutionAuditEvent.for_agent_run(queued).by_event_name("execution.rejected").last
              expect(event).to have_attributes(backend: be_in([ "elguapo", "aws-runner-1" ]),
                metadata: hash_including("reason" => "insufficient_docker_capacity"))
            end

            # @spec CONTAINER-RUNTIME-090
            it "records a policy fallback when all candidate snapshots are healthy but policy-limited" do
              stub_policy_limited_candidates
              allow(Rails.logger).to receive(:info)

              described_class.new.perform

              decision = queued.reload.external_metadata.fetch("host_placement_decision")
              expect(decision).to include("decision_mode" => "capacity_aware_fallback", "fallback_reason" => "policy_limited")
              expect(Rails.logger).to have_received(:info).with(
                hash_including(message: "process_run_queue.host_selected", selection_reason: "policy_fallback")
              )
            end
          end
        end
      end

      # @spec CONTAINER-RUNTIME-090
      it "keeps all-host policy exhaustion blocked with capacity-aware placement" do
        stub_multi_host_registry(build_host_registry(fallback_policy: "capacity_aware"))
        project = create(:project, :with_default_runner)
        project.created_by.settings.update!(run_concurrency_mode: "auto")
        queued = create_preferred_host_run(project: project, host: "local", fallback: "capacity_aware")
        stub_policy_decision(capacity_blocked_decision)
        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(queued.reload.temporal_workflow_id).to be_nil
      end

      # @spec CONTAINER-RUNTIME-090
      it "retains a cached host-safety denial for a later manual owner" do
        stub_multi_host_registry(build_host_registry(fallback_policy: "disabled"))
        auto_project = create(:project, :with_default_runner)
        auto_project.created_by.settings.update!(run_concurrency_mode: "auto")
        auto_run = create_host_selected_run(project: auto_project, host: "local", created_at: 2.minutes.ago)
        manual_run = create_host_selected_run(project: create(:project, :with_default_runner), host: "local", created_at: 1.minute.ago)
        stub_policy_decision(capacity_blocked_decision)
        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(auto_run.reload.temporal_workflow_id).to be_nil
        expect(manual_run.reload.temporal_workflow_id).to be_nil
        expect(Capacity::DockerSnapshot).to have_received(:call).with(backend: Containers.backend_for("local")).once
      end

      it "skips the Docker snapshot round trip for manual-only deployments" do
        # Resolving the deployment capacity policy requires a Docker system_info
        # + per-container stats round trip via policy_decision_for. For
        # pure-manual deployments the legacy run-count gate already bounds
        # admission, so the policy must stay lazy and never invoke
        # DockerSnapshot.call or Capacity::Policy.call on a pass with no
        # auto-mode candidate.
        create_queued_run_with_policy(max_concurrent_runs: 5)

        expect(Capacity::DockerSnapshot).not_to receive(:call)
        expect(Capacity::Policy).not_to receive(:call)

        described_class.new.perform
      end

      it "dispatches under manual limits when auto mode is disabled by deployment policy" do
        # auto_allowed: false means "stay in manual mode", not "block all dispatch".
        # With headroom under the user's manual limit, the run should start.
        queued_run = create_queued_run_with_policy(max_concurrent_runs: 5)
        queued_run.project.created_by.settings.update!(run_concurrency_mode: "auto")
        stub_policy_decision(remote_backend_decision)
        allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
          auto_mode_snapshot.merge(effective_agent_budget_bytes: 16.gigabytes)
        )

        expect(temporal_client).to receive(:start_workflow)

        described_class.new.perform

        expect(queued_run.reload.temporal_workflow_id).to be_present
      end

      it "blocks dispatch when the user is at manual capacity even if auto ceiling is higher" do
        # remote_backend_decision has effective_max_concurrent: 10, but auto_allowed
        # is false so only the user's manual limit (2) governs concurrency.
        project = create(:project, :with_default_runner)
        project.created_by.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: 2)
        create(:agent_run, :with_default_runner, :running, project: project)
        create(:agent_run, :with_default_runner, :running, project: project)
        queued_run = create(:agent_run, :with_default_runner, :queued, project: project)
        stub_policy_decision(remote_backend_decision)
        allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
          auto_mode_snapshot.merge(effective_agent_budget_bytes: 16.gigabytes)
        )

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(queued_run.reload.status).to eq("queued")
      end

      it "logs manual mode info when auto is disabled by deployment policy" do
        queued_run = create_queued_run_with_policy(max_concurrent_runs: 5)
        # The policy downgrade is only meaningful (and only consulted) for an
        # auto-mode user; manual-only deployments skip the snapshot entirely.
        queued_run.project.created_by.settings.update!(run_concurrency_mode: "auto")
        stub_policy_decision(missing_snapshot_decision)
        allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
          auto_mode_snapshot.merge(effective_agent_budget_bytes: 16.gigabytes)
        )
        allow(Rails.logger).to receive(:info)

        described_class.new.perform

        expect(Rails.logger).to have_received(:info).with(
          hash_including(
            message: "process_run_queue.capacity_policy_manual_mode",
            mode: "manual"
          )
        )
      end

      it "forwards the CI signal to the capacity policy" do
        queued_run = create_queued_run_with_policy(max_concurrent_runs: 5)
        # The policy is only consulted for auto-mode candidates, so the CI
        # signal only reaches Capacity::Policy when an auto-mode run is queued.
        queued_run.project.created_by.settings.update!(run_concurrency_mode: "auto")
        snapshot = ci_policy_snapshot
        sampled_snapshot = auto_mode_snapshot.merge(effective_agent_budget_bytes: 16.gigabytes)
        allow(Capacity::DockerSnapshot).to receive_messages(call: snapshot, fetch: sampled_snapshot)
        allow(ENV).to receive(:[]).with("CI").and_return("true")
        allow(ENV).to receive(:[]).with("PAID_DOCKER_BACKING_STORE_PROBE_PATH").and_return(nil)
        expect(Capacity::Policy).to receive(:call).with(snapshot: snapshot, ci: true).and_return(ci_policy_decision)
        expect(temporal_client).to receive(:start_workflow)

        described_class.new.perform

        expect(queued_run.reload.temporal_workflow_id).to be_present
      end

      it "falls back to manual limits when the policy cannot be resolved" do
        project = create_project_with_managed_claude
        project.created_by.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: 1)
        queued_run = create(:agent_run, :with_default_runner, :queued, project: project)
        create(:agent_run, :with_default_runner, :running, project: project)

        # The policy is consulted because the owner is in auto mode. When
        # DockerSnapshot.call raises, ProcessRunQueueJob should log the
        # failure — surfacing the policy_unknown reason — and fall back to
        # the legacy tenant_max_concurrent_runs limit (fail-safe, not fail-loud).
        allow(Capacity::DockerSnapshot).to receive(:call).and_raise(StandardError, "docker unavailable")
        allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
          available: false, reason: "docker_unavailable", snapshot_at: Time.current, confidence: "low"
        )
        allow(Rails.logger).to receive(:warn)

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(queued_run.reload.status).to eq("queued")
        expect(Rails.logger).to have_received(:warn).with(hash_including(
          message: "process_run_queue.capacity_policy_unavailable",
          reason: "policy_unknown"
        ))
      end

      it "keeps tenant max_concurrent_runs as a hard ceiling in auto mode" do
        project = create(:project, :with_default_runner)
        user = project.created_by
        user.settings.update!(run_concurrency_mode: "auto", max_concurrent_runs: 5)
        create(:tenant_setting, account: user.account, guardrails: { "max_concurrent_runs" => 3 })
        3.times { create(:agent_run, :with_default_runner, :running, project: project) }
        queued_run = create(:agent_run, :with_default_runner, :queued, project: project)
        stub_policy_decision(local_auto_decision)
        allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(
          available: true,
          effective_agent_budget_bytes: 16 * 1024 * 1024 * 1024,
          snapshot_at: Time.current,
          confidence: "high",
          docker_memory_bytes: 32 * 1024 * 1024 * 1024
        )

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(queued_run.reload.status).to eq("queued")
      end

      it "records a denial when Docker memory is exhausted even with run-count headroom" do # @spec QUEUE-TIER-012
        # RDR-043: a healthy local user with max_concurrent_runs = 5 must not
        # dispatch when available_memory_bytes is 0, even though the count
        # limit still has room. The policy's docker_memory_exhausted reason
        # is a hard capacity block that must leave the run queued rather than
        # fall back to the legacy manual-count check.
        queued_run = create_queued_run_with_policy(max_concurrent_runs: 5)
        queued_run.project.created_by.settings.update!(run_concurrency_mode: "auto")
        stub_policy_decision(capacity_blocked_decision)

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(queued_run.reload.status).to eq("queued")
        event = ExecutionAuditEvent.for_agent_run(queued_run).by_event_name("execution.rejected").last
        expect(event.metadata).to include("reason" => "insufficient_docker_capacity")
        expect(queued_run.queue_admission_explanation[:admission]).to include(
          state: "denied", reason: "insufficient_docker_capacity"
        )
      end

      it "logs the capacity block reason when admission is denied" do
        queued_run = create_queued_run_with_policy(max_concurrent_runs: 5)
        queued_run.project.created_by.settings.update!(run_concurrency_mode: "auto")
        stub_policy_decision(capacity_blocked_decision)
        allow(Rails.logger).to receive(:info)

        described_class.new.perform

        expect(Rails.logger).to have_received(:info).with(
          hash_including(
            message: "process_run_queue.capacity_blocked",
            reasons: include("docker_memory_exhausted")
          )
        )
      end

      it "logs Docker sampling timeout blocks as a host-safety capacity denial" do
        queued_run = create_queued_run_with_policy(max_concurrent_runs: 5)
        queued_run.project.created_by.settings.update!(run_concurrency_mode: "auto")
        stub_policy_decision(sampling_budget_blocked_decision)
        allow(Rails.logger).to receive(:info)

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        expect(queued_run.reload.status).to eq("queued")
        expect(Rails.logger).to have_received(:info).with(
          hash_including(
            message: "process_run_queue.capacity_blocked",
            reasons: include("docker_sampling_budget_exceeded")
          )
        )
      end

      # @spec CONTAINER-RUNTIME-026
      it "parks provisioning-rate-limited runs until the admission window reopens" do
        queued_run = create_queued_run_with_policy(max_concurrent_runs: 5)
        queued_run.project.created_by.settings.update!(run_concurrency_mode: "auto")
        stub_policy_decision(local_auto_decision)
        allow(Rails.logger).to receive(:info)
        available_at = Time.utc(2026, 8, 17, 12, 5, 0)
        stub_global_provisioning_rate_limit(available_at:)

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        queued_run.reload
        expect(queued_run.status).to eq("rate_limited")
        expect(queued_run.rate_limited_until).to eq(available_at)
        expect(queued_run.external_metadata["capacity_park_reason"]).to eq("global_provisioning_rate_limit")
        expect_execution_rejected_event(
          queued_run,
          reason: "global_provisioning_rate_limit",
          rate_limited_until: available_at
        )
      end

      # @spec CONTAINER-RUNTIME-055
      it "parks backing-storage-reserve-exhausted runs until the bounded recheck" do
        queued_run = create_queued_run_with_policy(max_concurrent_runs: 5)
        queued_run.project.created_by.settings.update!(run_concurrency_mode: "auto")
        stub_policy_decision(local_auto_decision)
        allow(Rails.logger).to receive(:info)
        available_at = Time.utc(2026, 8, 17, 12, 5, 0)
        allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(auto_mode_snapshot)
        allow(Containers::BackendScheduler).to receive(:call).and_return(default_local_host_selection_result)
        allow(Capacity::RunAdmission).to receive(:preview).and_return(
          backing_storage_reserve_denied_admission(available_at:)
        )

        expect(temporal_client).not_to receive(:start_workflow)

        described_class.new.perform

        queued_run.reload
        expect(queued_run).to have_attributes(status: "rate_limited", rate_limited_until: available_at)
        expect(queued_run.external_metadata["capacity_park_reason"]).to eq("backing_storage_reserve_exhausted")
        expect_execution_rejected_event(
          queued_run,
          reason: "backing_storage_reserve_exhausted",
          rate_limited_until: available_at
        )
      end

      shared_examples "parks spend-limited admission" do |scope:, blocked_scope: nil|
        # @spec INFRA-SPEND-002
        it "parks #{scope} spend denials until the spend window resets" do
          available_at = Time.utc(2026, 8, 17, 12, 5, 0)
          queued_run = prepare_spend_limited_admission(job: job, scope: scope, available_at: available_at)

          expect(temporal_client).not_to receive(:start_workflow)

          job.perform

          expect_spend_limited_run(queued_run:, scope:, available_at:)
          expect_spend_scope_block(job:, queued_run:, blocked_scope:)
        end
      end

      it_behaves_like "parks spend-limited admission", scope: "global"
      it_behaves_like "parks spend-limited admission", scope: "account", blocked_scope: :account
      it_behaves_like "parks spend-limited admission", scope: "project", blocked_scope: :project

      it "preserves unrelated external metadata when parking for capacity" do
        queued_run = create(:agent_run, :with_default_runner, :queued, external_metadata: { "keep" => "value" })
        allow(Rails.logger).to receive(:info)

        job.send(:park_run_for_capacity, queued_run, Time.utc(2026, 8, 17, 12, 5, 0), "project_provisioning_rate_limit")

        queued_run.reload
        expect(queued_run.external_metadata).to include(
          "keep" => "value",
          "capacity_park_reason" => "project_provisioning_rate_limit"
        )
      end

      # @spec CONTAINER-RUNTIME-090
      it "logs pending non-agent reservation headroom alongside a capacity denial" do
        queued_run = create(:agent_run, :queued)
        reservation_diagnostics = [ {
          reservation_id: "rsv_1", kind: "review_dependency_image", account_id: queued_run.project.account_id,
          project_id: queued_run.project_id, container_host: "local", capacity_class: "background",
          profile_name: "review_dependency_image", profile_version: 1, memory_bytes: 3.gigabytes,
          age_seconds: 12, expires_at: 1.minute.from_now, defer_reason: "capacity_wait"
        } ]
        admission = { reason: "insufficient_docker_capacity", selected_host: "local",
          pending_non_agent_memory_bytes: 3.gigabytes, pending_non_agent_reservations: reservation_diagnostics }
        allow(Rails.logger).to receive(:info)

        job.send(:log_capacity_skip, queued_run, admission, host_selection: default_local_host_selection_result,
          host_placement_decision: {})

        expect(Rails.logger).to have_received(:info).with(
          hash_including(
            message: "process_run_queue.capacity_denied",
            pending_non_agent_memory_bytes: 3.gigabytes,
            pending_non_agent_reservation_count: 1,
            pending_non_agent_reservations: reservation_diagnostics
          )
        )
      end

      # @spec CONTAINER-RUNTIME-090
      it "bounds how many pending non-agent reservations reach the log line" do
        queued_run = create(:agent_run, :queued)
        reservation_diagnostics = Array.new(described_class::MAX_LOGGED_PENDING_NON_AGENT_RESERVATIONS + 2) do |index|
          { reservation_id: "rsv_#{index}", kind: "review_dependency_image" }
        end
        admission = { reason: "insufficient_docker_capacity", selected_host: "local",
          pending_non_agent_memory_bytes: 3.gigabytes, pending_non_agent_reservations: reservation_diagnostics }
        allow(Rails.logger).to receive(:info)

        job.send(:log_capacity_skip, queued_run, admission, host_selection: default_local_host_selection_result,
          host_placement_decision: {})

        expect(Rails.logger).to have_received(:info).with(
          hash_including(
            pending_non_agent_reservation_count: reservation_diagnostics.size,
            pending_non_agent_reservations: reservation_diagnostics.first(described_class::MAX_LOGGED_PENDING_NON_AGENT_RESERVATIONS)
          )
        )
      end
    end
  end

  def create_queued_run_with_policy(max_concurrent_runs:)
    project = create_project_with_managed_claude
    project.created_by.settings.update!(max_concurrent_runs: max_concurrent_runs)
    create(:agent_run, :with_default_runner, :queued, project: project)
  end

  def stub_policy_decision(decision)
    allow(Capacity::Policy).to receive(:call).and_return(decision)
  end

  def stub_auto_mode_capacity(snapshot)
    stub_policy_decision(local_auto_decision)
    allow(Capacity::DockerSnapshot).to receive(:fetch).and_return(snapshot)
  end

  def remote_backend_decision
    remote_snapshot = Capacity::DockerSnapshot::Snapshot.new(
      backend_identifier: "remote",
      backend_kind: "remote",
      backend_shared: true,
      docker_cpu_count: 8,
      docker_memory_bytes: 16_000_000_000,
      usage_buckets: {},
      available_memory_bytes: 8_000_000_000,
      agent_container_count: 0,
      snapshot_at: Time.current,
      confidence: 1.0,
      degraded: false,
      degraded_reasons: []
    )

    allow(Capacity::DockerSnapshot).to receive(:call).and_return(remote_snapshot)

    Capacity::Policy::Decision.new(
      mode: Capacity::Policy::MANUAL,
      environment: Capacity::Policy::ENVIRONMENT_LINUX_DOCKER,
      auto_allowed: false,
      auto_allowed_reasons: [ "deployment_gate" ],
      blocked_reasons: [ Capacity::BlockedReason[:auto_mode_disabled_for_deployment] ],
      admission_uses_cpu: false,
      degraded: false,
      degraded_reasons: [],
      effective_max_concurrent: 10,
      snapshot_present: true
    )
  end

  def missing_snapshot_decision
    allow(Capacity::DockerSnapshot).to receive(:call).and_return(nil)

    Capacity::Policy::Decision.new(
      mode: Capacity::Policy::MANUAL,
      environment: Capacity::Policy::ENVIRONMENT_UNKNOWN,
      auto_allowed: false,
      auto_allowed_reasons: [ "deployment_gate" ],
      blocked_reasons: [ Capacity::BlockedReason[:docker_unavailable] ],
      admission_uses_cpu: false,
      degraded: true,
      degraded_reasons: [ "no_snapshot" ],
      effective_max_concurrent: 4,
      snapshot_present: false
    )
  end

  def local_auto_decision
    local_snapshot = Capacity::DockerSnapshot::Snapshot.new(
      backend_identifier: "local",
      backend_kind: "local",
      backend_shared: false,
      docker_cpu_count: 8,
      docker_memory_bytes: 16_000_000_000,
      usage_buckets: Capacity::DockerSnapshot::EMPTY_BUCKETS,
      available_memory_bytes: 8_000_000_000,
      agent_container_count: 0,
      snapshot_at: Time.current,
      confidence: 1.0,
      degraded: false,
      degraded_reasons: []
    )

    allow(Capacity::DockerSnapshot).to receive(:call).and_return(local_snapshot)

    Capacity::Policy::Decision.new(
      mode: Capacity::Policy::AUTO,
      environment: Capacity::Policy::ENVIRONMENT_LINUX_DOCKER,
      auto_allowed: true,
      auto_allowed_reasons: [ "environment_default" ],
      blocked_reasons: [],
      admission_uses_cpu: false,
      degraded: false,
      degraded_reasons: [],
      effective_max_concurrent: 10,
      snapshot_present: true
    )
  end

  def capacity_blocked_decision
    exhausted_snapshot = Capacity::DockerSnapshot::Snapshot.new(
      backend_identifier: "local",
      backend_kind: "local",
      backend_shared: false,
      docker_cpu_count: 8,
      docker_memory_bytes: 16_000_000_000,
      usage_buckets: Capacity::DockerSnapshot::EMPTY_BUCKETS,
      available_memory_bytes: 0,
      agent_container_count: 5,
      snapshot_at: Time.current,
      confidence: 1.0,
      degraded: false,
      degraded_reasons: []
    )

    allow(Capacity::DockerSnapshot).to receive(:call).and_return(exhausted_snapshot)

    Capacity::Policy::Decision.new(
      mode: Capacity::Policy::MANUAL,
      environment: Capacity::Policy::ENVIRONMENT_LINUX_DOCKER,
      auto_allowed: false,
      auto_allowed_reasons: [ "docker_memory_exhausted" ],
      blocked_reasons: [ Capacity::BlockedReason[:docker_memory_exhausted] ],
      admission_uses_cpu: false,
      degraded: true,
      degraded_reasons: [ "docker_exhausted" ],
      effective_max_concurrent: 10,
      snapshot_present: true
    )
  end

  def sampling_budget_blocked_decision
    degraded_snapshot = Capacity::DockerSnapshot::Snapshot.new(
      backend_identifier: "local",
      backend_kind: "local",
      backend_shared: false,
      docker_cpu_count: 8,
      docker_memory_bytes: 16_000_000_000,
      usage_buckets: Capacity::DockerSnapshot::EMPTY_BUCKETS.merge(
        paid_agents: Capacity::DockerSnapshot::Bucket.new(container_count: 4, memory_bytes: 0, cpu_percent: 0.0)
      ),
      available_memory_bytes: 0,
      agent_container_count: 4,
      snapshot_at: Time.current,
      confidence: 0.1,
      degraded: true,
      degraded_reasons: [ "container_sampling_budget_exceeded" ]
    )

    allow(Capacity::DockerSnapshot).to receive(:call).and_return(degraded_snapshot)

    Capacity::Policy::Decision.new(
      mode: Capacity::Policy::MANUAL,
      environment: Capacity::Policy::ENVIRONMENT_LINUX_DOCKER,
      auto_allowed: false,
      auto_allowed_reasons: [ "metrics_missing" ],
      blocked_reasons: [ Capacity::BlockedReason[:docker_sampling_budget_exceeded] ],
      admission_uses_cpu: false,
      degraded: true,
      degraded_reasons: [ "container_sampling_budget_exceeded" ],
      effective_max_concurrent: 10,
      snapshot_present: true
    )
  end

  def ci_policy_snapshot
    Capacity::DockerSnapshot::Snapshot.new(
      backend_identifier: "local",
      backend_kind: "local",
      backend_shared: false,
      docker_cpu_count: 8,
      docker_memory_bytes: 16_000_000_000,
      usage_buckets: Capacity::DockerSnapshot::EMPTY_BUCKETS,
      available_memory_bytes: 8_000_000_000,
      agent_container_count: 0,
      snapshot_at: Time.current,
      confidence: 1.0,
      degraded: false,
      degraded_reasons: []
    )
  end

  def ci_policy_decision
    Capacity::Policy::Decision.new(
      mode: Capacity::Policy::MANUAL,
      environment: Capacity::Policy::ENVIRONMENT_CI,
      auto_allowed: false,
      auto_allowed_reasons: [],
      blocked_reasons: [ Capacity::BlockedReason[:auto_mode_disabled_for_deployment] ],
      admission_uses_cpu: false,
      degraded: false,
      degraded_reasons: [],
      effective_max_concurrent: 2,
      snapshot_present: true
    )
  end

  describe "#temporal_priority_for" do # @spec QUEUE-TIER-001
    let(:project) { create(:project, :with_default_runner) }
    let(:expected_temporal_keys) do
      {
        manual: 1,
        operator_coding: 2,
        pr_p1: 3,
        pr_p2: 3,
        pr_p3: 3,
        pr_continue: 3,
        issue_p1: 4,
        issue_p2: 4,
        issue_p3: 5,
        auto_pick: 5
      }
    end

    def issue_run(label: nil)
      issue = create(:issue, project: project, labels: Array(label))
      create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "automatic", issue: issue)
    end

    def pr_run(github_number:, label: nil)
      create(:issue, project: project, is_pull_request: true, github_number: github_number, labels: Array(label))
      create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "automatic", source_pull_request_number: github_number)
    end

    def runs_by_tier
      {
        manual: create(:agent_run, :with_default_runner, :queued, project: project, trigger_type: "manual"),
        operator_coding: create(:agent_run, :with_default_runner, :queued, :automatic, project: project, goal: "create_pr",
          auto_pick: true, operator_coding_priority_requested_at: Time.current),
        pr_p1: pr_run(github_number: 101, label: "P1"),
        pr_p2: pr_run(github_number: 102, label: "P2"),
        pr_p3: pr_run(github_number: 103, label: "P3"),
        pr_continue: pr_run(github_number: 104),
        issue_p1: issue_run(label: "P1"),
        issue_p2: issue_run(label: "P2"),
        issue_p3: issue_run(label: "P3"),
        auto_pick: issue_run
      }
    end

    it "compresses all queue tiers into the default Temporal 1..5 range" do
      actual_keys = runs_by_tier.transform_values { |run| temporal_priority_for(run).priority_key }

      expect(actual_keys).to eq(expected_temporal_keys)
    end
  end
end
