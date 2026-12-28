# frozen_string_literal: true

require "rails_helper"

RSpec.describe Capacity::RunAdmission do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:project) { create(:project, account: account, created_by: user) }
  let(:docker_snapshot) do
    {
      available: true,
      effective_agent_budget_bytes: 20.gigabytes,
      snapshot_at: Time.current,
      confidence: "high",
      docker_memory_bytes: 32.gigabytes
    }
  end
  let(:infra_limits) do
    {
      global_requested_cpu_quota_limit: 2_000_000,
      host_requested_cpu_quota_limit: 1_000_000,
      global_requested_memory_bytes_limit: 64.gigabytes,
      host_requested_memory_bytes_limit: 32.gigabytes,
      global_requested_disk_bytes_limit: 24.gigabytes,
      host_requested_disk_bytes_limit: 12.gigabytes,
      max_execution_cpu_quota_limit: 400_000,
      max_execution_memory_bytes_limit: 16.gigabytes,
      max_execution_disk_bytes_limit: 4.gigabytes,
      provisioning_rate_window_seconds: 600,
      global_provisionings_per_window_limit: 10,
      account_provisionings_per_window_limit: 5,
      project_provisionings_per_window_limit: 3
    }
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("PAID_DOCKER_BACKING_STORE_PROBE_PATH").and_return(nil)
    user.settings.update!(
      run_concurrency_mode: "auto",
      max_concurrent_runs: nil,
      container_memory_bytes: 6.gigabytes
    )
    allow(Capacity::InfrastructureLimits).to receive(:current).and_return(infra_limits)
  end

  # @spec CONTAINER-RUNTIME-027
  it "uses the candidate host memory for both its capacity check and recorded request" do
    host = create(:docker_host, account: account, default_agent_memory_gib: 3)
    docker_snapshot[:effective_agent_budget_bytes] = 3.5.gigabytes
    decision = described_class.preview(user: user, project: project, selected_host: host.identifier,
      docker_snapshot: docker_snapshot)

    expect(decision[:allowed]).to be(true)
    expect(decision[:requested_memory_bytes]).to eq(3.gigabytes)
    expect(decision[:requested_resources]).to include(memory_bytes: 3.gigabytes)
  end

  # @spec CONTAINER-RUNTIME-027
  it "keeps the workload preset in the request returned to the dispatcher" do
    run = create(:agent_run, project: project, external_metadata: { "requested_resources" => { "profile" => "small" } })
    decision = described_class.preview(user: user, project: project, agent_run: run, docker_snapshot: docker_snapshot)

    expect(decision[:requested_resources]).to include(profile: "small")
  end

  # @spec CONTAINER-RUNTIME-064
  it "admits the explicit build request rather than the user's agent default" do
    infra_limits[:max_execution_memory_bytes_limit] = 2.gigabytes
    decision = described_class.call(user: user, project: project, docker_snapshot: docker_snapshot,
      requested_resources: { cpu_quota: 100_000, memory_bytes: 2.gigabytes, disk_bytes: 3.gigabytes })
    expect(decision[:allowed]).to be(true)
  end

  # @spec CONTAINER-RUNTIME-064
  it "rejects nonpositive resource overrides before admission" do
    expect {
      described_class.call(user: user, requested_resources: { cpu_quota: -1, memory_bytes: 1, disk_bytes: 1 })
    }.to raise_error(ArgumentError, /positive/)
  end

  context "when an image request has a scheduler capacity promise" do
    let(:build_request) { create(:review_dependency_build, project: project, user: user, status: "pending_admission") }
    let!(:reservation) { create(:execution_reservation, review_dependency_build: build_request) }

    before do
      user.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 10,
        max_parallel_agents_per_project: 1)
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-009
    it "does not reserve capacity for an ordinary requested record" do
      decision = described_class.call(user: user, project: project)

      expect(decision[:allowed]).to be(true)
      expect(decision[:project_active_count]).to eq(0)
    end

    # @spec CONTAINER-RUNTIME-090
    it "reports safe pending non-agent reservation diagnostics without source payloads" do
      reservation.update!(state: "waiting", defer_reason: "capacity_wait")

      decision = described_class.call(user: user, project: project, docker_snapshot: docker_snapshot)

      expect(decision[:pending_non_agent_memory_bytes]).to eq(3.gigabytes)
      expect(decision[:pending_non_agent_reservations]).to include(
        include(kind: "review_dependency_image", account_id: account.id, project_id: project.id,
          profile_name: "review_dependency_image", defer_reason: "capacity_wait")
      )
      expect(decision[:pending_non_agent_reservations].first).not_to have_key(:source_identity)
    end

    # @spec CONTAINER-RUNTIME-090
    it "excludes the candidate's own waiting claim from pending non-agent diagnostics" do
      reservation.update!(state: "waiting", defer_reason: "capacity_wait")

      decision = described_class.call(user: user, project: project, selected_host: "local",
        execution_reservation: reservation, requested_resources: reservation.requested_resources,
        docker_snapshot: docker_snapshot)

      expect(decision[:pending_non_agent_reservations]).to be_empty
      expect(decision[:pending_non_agent_memory_bytes]).to eq(0)
    end

    # @spec CONTAINER-RUNTIME-090
    # The review-dependency image reservation is the only wired pending
    # non-agent producer today; acceptance/maintenance producers still need
    # their request-to-reservation lifecycle (#5520). This asserts the
    # delivered behavior: a waiting non-agent reservation holds its declared
    # host-scoped memory against an otherwise admissible agent, and the same
    # reservation is surfaced in the safe pending non-agent diagnostics.
    it "holds a pending non-agent reservation's host headroom against an otherwise admissible agent" do
      reservation.update!(state: "waiting", defer_reason: "capacity_wait")
      user.settings.update!(max_parallel_agents_per_project: 10)

      decision = described_class.call(user: user, project: project,
        docker_snapshot: docker_snapshot.merge(effective_agent_budget_bytes: 4.gigabytes),
        requested_resources: { cpu_quota: 100_000, memory_bytes: 2.gigabytes, disk_bytes: 1.gigabyte })

      expect(decision).to include(allowed: false, reason: "insufficient_docker_capacity")
      expect(decision[:available_memory_bytes]).to eq(1.gigabyte)
      expect(decision[:pending_non_agent_memory_bytes]).to eq(3.gigabytes)
      expect(decision[:pending_non_agent_reservations]).to include(
        include(kind: "review_dependency_image", profile_name: "review_dependency_image",
          defer_reason: "capacity_wait")
      )
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-009
    it "prevents an agent refill from taking the image's promised project slot" do
      reservation.update!(state: "waiting")

      decision = described_class.call(user: user, project: project)

      expect(decision[:allowed]).to be(false)
      expect(decision[:reason]).to eq("project_hard_ceiling")
      expect(decision[:project_active_count]).to eq(1)
    end

    # @spec EXECUTION-ADMISSION-003
    it "releases an unstarted promise when its finite request window expires" do
      reservation.update!(state: "waiting")

      travel_to(reservation.request_expires_at + 1.second) do
        decision = described_class.call(user: user, project: project)
        expect(decision[:allowed]).to be(true)
        expect(decision[:project_active_count]).to eq(0)
      end
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-009
    it "does not count the promise again after the source build owns admission" do
      reservation.update!(state: "waiting")
      reservation.update!(state: "admitted", admitted_at: Time.current)
      build_request.update!(status: "queued")

      decision = described_class.call(user: user, project: project)

      expect(decision[:project_active_count]).to eq(1)
      expect(decision[:global_active_count]).to eq(1)
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-009
    it "preserves global slots even when the later candidate belongs to another project" do
      reservation.update!(state: "waiting")
      allow(Capacity::GlobalLimit).to receive_messages(enabled?: true, max_concurrent_executions: 1)
      other_project = create(:project, account: account, created_by: user)

      decision = described_class.call(user: user, project: other_project)

      expect(decision[:allowed]).to be(false)
      expect(decision[:global_active_count]).to eq(1)
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-009
    it "excludes only the matching candidate's own waiting claim" do
      reservation.update!(state: "waiting")

      decision = described_class.call(user: user, project: project, selected_host: "local",
        execution_reservation: reservation, requested_resources: reservation.requested_resources,
        docker_snapshot: docker_snapshot)

      expect(decision[:allowed]).to be(true)
      expect(decision[:project_active_count]).to eq(0)
      expect(decision[:current_global_requested_memory_bytes]).to eq(0)
    end

    # @spec EXECUTION-ADMISSION-003
    it "refuses an exclusion that does not match the candidate's declared resources" do
      reservation.update!(state: "waiting")

      expect {
        described_class.call(user: user, project: project, selected_host: "local",
          execution_reservation: reservation,
          requested_resources: reservation.requested_resources.merge(memory_bytes: 1.gigabyte))
      }.to raise_error(ArgumentError, /match/)
    end

    %w[manual auto].each do |mode|
      # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-009
      it "protects promised memory against a #{mode} agent that fits the remaining quota slots" do
        reservation.update!(state: "waiting")
        user.settings.update!(run_concurrency_mode: mode, max_parallel_agents_per_project: 10)

        decision = described_class.call(user: user, project: project,
          docker_snapshot: docker_snapshot.merge(effective_agent_budget_bytes: 4.gigabytes),
          requested_resources: { cpu_quota: 100_000, memory_bytes: 2.gigabytes, disk_bytes: 1.gigabyte })

        expect(decision[:allowed]).to be(false)
        expect(decision[:reason]).to eq("insufficient_docker_capacity")
        expect(decision[:available_memory_bytes]).to eq(1.gigabyte)
      end

      # @spec EXECUTION-ADMISSION-003
      it "retains another tenant's unobserved growth when protecting promises in #{mode} mode" do
        reservation.update!(state: "waiting")
        user.settings.update!(run_concurrency_mode: mode, max_parallel_agents_per_project: 10)
        other_project = create(:project, account: create(:account))
        create(:agent_run, :running, project: other_project, container_host: "local",
          external_metadata: { "requested_resources" => {
            "cpu_quota" => 100_000, "memory_bytes" => 4.gigabytes, "disk_bytes" => 1.gigabyte
          } })
        allow(Capacity::GlobalLimit).to receive_messages(enabled?: true, max_concurrent_executions: 99)

        decision = TenantContext.with(account) do
          described_class.call(user: user, project: project,
            docker_snapshot: docker_snapshot.merge(effective_agent_budget_bytes: 5.gigabytes, agent_memory_bytes: 1.gigabyte),
            requested_resources: { cpu_quota: 100_000, memory_bytes: 1.gigabyte, disk_bytes: 1.gigabyte })
        end

        expect(decision[:allowed]).to be(false)
        expect(decision[:reason]).to eq("insufficient_docker_capacity")
        expect(decision[:available_memory_bytes]).to eq(0)
      end
    end

    [ 0, 512.megabytes ].each do |observed_bytes|
      # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-009
      it "reserves the admitted small profile with #{observed_bytes} observed bytes instead of the agent default" do
        reservation.update!(state: "waiting")
        user.settings.update!(run_concurrency_mode: "auto", max_parallel_agents_per_project: 10,
          container_memory_bytes: 4.gigabytes)
        create(:agent_run, :running, project: project, container_host: "local",
          external_metadata: requested_resource_metadata(cpu_quota: 100_000,
            memory_bytes: 1.gigabyte, disk_bytes: 1.gigabyte))
        allow(Capacity::GlobalLimit).to receive_messages(enabled?: true, max_concurrent_executions: 99)

        decision = described_class.call(user: user, project: project,
          docker_snapshot: docker_snapshot.merge(effective_agent_budget_bytes: 5.gigabytes, agent_memory_bytes: observed_bytes),
          requested_resources: { cpu_quota: 100_000, memory_bytes: 1.gigabyte, disk_bytes: 1.gigabyte })

        expect(decision[:allowed]).to be(true)
        expect(decision[:reserved_agent_memory_bytes]).to eq(1.gigabyte)
        expect(decision[:available_memory_bytes]).to eq(1.gigabyte + observed_bytes)
      end
    end
  end

  def admission_for(host:, limit:)
    described_class.call(
      user: user,
      project: project,
      docker_snapshot: docker_snapshot,
      selected_host: host,
      selected_host_limit: limit
    )
  end

  def low_backing_storage_snapshot
    docker_snapshot.merge(
      backing_storage_available: true,
      backing_storage_scope: "configured_docker_backing_store_probe",
      backing_storage_available_bytes: 5.gigabytes,
      backing_storage_observed_at: Time.current
    )
  end

  def requested_resource_metadata(cpu_quota:, memory_bytes:, disk_bytes:)
    {
      "requested_resources" => {
        "cpu_quota" => cpu_quota,
        "memory_bytes" => memory_bytes,
        "disk_bytes" => disk_bytes
      }
    }
  end

  def create_requested_run!(host: nil, provisioning_started_at: nil, cpu_quota: 200_000, memory_bytes: 2.gigabytes, disk_bytes: 1.gigabyte)
    create(
      :agent_run,
      :running,
      project: project,
      container_host: host,
      provisioning_started_at: provisioning_started_at,
      external_metadata: requested_resource_metadata(
        cpu_quota: cpu_quota,
        memory_bytes: memory_bytes,
        disk_bytes: disk_bytes
      ).tap do |metadata|
        metadata["provisioning_started_at"] = provisioning_started_at if provisioning_started_at
      end
    )
  end

  def create_requested_run_for!(target_project, host: nil, provisioning_started_at: nil, cpu_quota: 200_000, memory_bytes: 2.gigabytes, disk_bytes: 1.gigabyte)
    create(
      :agent_run,
      :running,
      project: target_project,
      container_host: host,
      provisioning_started_at: provisioning_started_at,
      external_metadata: requested_resource_metadata(
        cpu_quota: cpu_quota,
        memory_bytes: memory_bytes,
        disk_bytes: disk_bytes
      ).tap do |metadata|
        metadata["provisioning_started_at"] = provisioning_started_at if provisioning_started_at
      end
    )
  end

  # Records TenantContext.bypass_enabled? at the moment each host-aggregate
  # agent_runs query executes, so specs can assert the load happened inside
  # the RLS bypass even though the privileged spec connection cannot rely on
  # row-level security itself to filter rows.
  def host_aggregate_bypass_observer(states)
    lambda do |*, payload|
      sql = payload[:sql]
      return unless sql.include?('FROM "agent_runs"') && sql.include?("COALESCE(NULLIF(container_host")

      return if sql.include?('JOIN "projects"') || sql.include?('"agent_runs"."project_id"')

      states << TenantContext.bypass_enabled?
    end
  end

  describe ".call" do
    # @spec CONTAINER-RUNTIME-055
    it "defers a low-request run when fresh backing-store headroom reaches the reserve" do
      result = described_class.call(
        user: user,
        project: project,
        mode: UserSetting::RUN_CONCURRENCY_MODE_MANUAL,
        docker_snapshot: low_backing_storage_snapshot,
        selected_host: "local",
        selected_host_limit: 8
      )

      expect(result).to include(
        allowed: false,
        reason: "backing_storage_reserve_exhausted",
        backing_storage_scope: "configured_docker_backing_store_probe",
        backing_storage_available_bytes: 5.gigabytes,
        backing_storage_operator_action: "Reclaim or expand the measured Docker backing store; do not delete volumes or database data automatically."
      )
      expect(result[:rate_limited_until]).to be_within(1.second).of(1.minute.from_now)
    end

    # @spec CONTAINER-RUNTIME-055
    it "does not deny healthy recovery or unavailable backing-store evidence" do
      healthy = docker_snapshot.merge(
        backing_storage_available: true,
        backing_storage_available_bytes: 6.gigabytes,
        backing_storage_observed_at: Time.current
      )
      unavailable = docker_snapshot.merge(
        backing_storage_available: false,
        backing_storage_reason: "backing_storage_unsupported"
      )

      expect(described_class.call(user: user, project: project, docker_snapshot: healthy, selected_host: "local", selected_host_limit: 8)[:allowed]).to be(true)
      expect(described_class.call(user: user, project: project, docker_snapshot: unavailable, selected_host: "local", selected_host_limit: 8)[:allowed]).to be(true)
    end

    # @spec CONTAINER-RUNTIME-055
    it "keeps a direct backing-store probe timeout unavailable" do
      backend = instance_double(
        Containers::Backends::LocalDocker,
        all_host_identifiers: [ "local" ],
        remote?: false
      )
      allow(backend).to receive(:backing_storage_observation).and_raise(Timeout::Error)
      allow(Containers).to receive(:backend_for).with("local").and_return(backend)

      result = described_class.call(
        user: user,
        project: project,
        mode: UserSetting::RUN_CONCURRENCY_MODE_MANUAL,
        selected_host: "local",
        selected_host_limit: 8
      )

      expect(result).to include(
        allowed: true,
        backing_storage_available: false,
        backing_storage_reason: "backing_storage_unavailable"
      )
    end

    # @spec CONTAINER-RUNTIME-055
    [ nil, "not-a-byte-count", -1 ].each do |available_bytes|
      it "keeps #{available_bytes.inspect} injected backing-store evidence unavailable" do
        malformed = docker_snapshot.merge(
          backing_storage_available: true,
          backing_storage_scope: "configured_docker_backing_store_probe",
          backing_storage_available_bytes: available_bytes,
          backing_storage_observed_at: Time.current
        )

        result = described_class.call(user: user, project: project, docker_snapshot: malformed, selected_host: "local", selected_host_limit: 8)

        expect(result).to include(
          allowed: true,
          backing_storage_available: false,
          backing_storage_reason: "backing_storage_measurement_invalid"
        )
      end
    end

    it "counts active runs against the selected host limit only" do
      create(:agent_run, :running, project: project, container_host: "local")
      3.times { create(:agent_run, :running, project: project, container_host: "elguapo") }

      local_result = admission_for(host: "local", limit: 2)
      elguapo_result = admission_for(host: "elguapo", limit: 4)
      aws_result = admission_for(host: "aws-runner-1", limit: 8)

      expect(local_result[:host_active_count]).to eq(1)
      expect(local_result[:host_available_slots]).to eq(1)
      expect(elguapo_result[:host_active_count]).to eq(3)
      expect(elguapo_result[:host_available_slots]).to eq(1)
      expect(aws_result[:host_active_count]).to eq(0)
      expect(aws_result[:host_available_slots]).to eq(8)
    end

    # @spec CONTAINER-RUNTIME-003
    it "counts claimed runs against their planned host before provisioning commits" do
      # Claimed run admitted for elguapo but not yet provisioned: container_host
      # is blank and the planned host is recorded in external_metadata, exactly
      # as ProcessRunQueueJob#start_claimed_run leaves it.
      create(:agent_run, :queued, project: project, container_host: nil,
                                  temporal_workflow_id: "claimed",
                                  external_metadata: { "planned_container_host" => "elguapo" })
      create(:agent_run, :running, project: project, container_host: "elguapo")

      elguapo_result = admission_for(host: "elguapo", limit: 4)
      local_result = admission_for(host: "local", limit: 2)

      # The claimed run charges elguapo (its planned host), not local, so a
      # remote host cannot be over-admitted during the claim window.
      expect(elguapo_result[:host_active_count]).to eq(2)
      expect(elguapo_result[:host_available_slots]).to eq(2)
      expect(local_result[:host_active_count]).to eq(0)
    end

    it "returns a host concurrency denial when the selected host is full" do
      4.times { create(:agent_run, :running, project: project, container_host: "elguapo") }

      result = described_class.call(
        user: user,
        project: project,
        docker_snapshot: docker_snapshot,
        selected_host: "elguapo",
        selected_host_limit: 4
      )

      expect(result[:allowed]).to be false
      expect(result[:reason]).to eq("host_hard_ceiling")
      expect(result[:selected_host]).to eq("elguapo")
      expect(result[:host_active_count]).to eq(4)
      expect(result[:host_available_slots]).to eq(0)
    end

    # @spec CONTAINER-RUNTIME-025
    it "denies when the projected global requested memory would exceed the aggregate ceiling" do
      allow(Capacity::InfrastructureLimits).to receive(:current).and_return(
        infra_limits.merge(global_requested_memory_bytes_limit: 16.gigabytes)
      )

      2.times { create_requested_run!(memory_bytes: 6.gigabytes) }

      result = admission_for(host: "local", limit: 8)

      expect(result[:allowed]).to be false
      expect(result[:reason]).to eq("global_requested_memory_ceiling")
      expect(result[:current_global_requested_memory_bytes]).to eq(12.gigabytes)
      expect(result[:global_requested_memory_bytes_limit]).to eq(16.gigabytes)
    end

    # @spec CONTAINER-RUNTIME-025
    it "denies when the projected selected-host requested cpu would exceed the backend ceiling" do
      allow(Capacity::InfrastructureLimits).to receive(:current).and_return(
        infra_limits.merge(host_requested_cpu_quota_limit: 500_000)
      )

      2.times { create_requested_run!(host: "elguapo") }

      result = admission_for(host: "elguapo", limit: 8)

      expect(result[:allowed]).to be false
      expect(result[:reason]).to eq("host_requested_cpu_ceiling")
      expect(result[:current_host_requested_cpu_quota]).to eq(400_000)
      expect(result[:host_requested_cpu_quota_limit]).to eq(500_000)
    end

    # @spec CONTAINER-RUNTIME-025
    # Admission runs tenant-scoped in production (e.g. CheckRunCapacityActivity
    # under TenantContext.with(account)), while agent_runs has FORCE ROW LEVEL
    # SECURITY. The host aggregate must therefore be loaded while system access
    # is active — a relation that only escapes the bypass block before being
    # loaded would run RLS-scoped to the calling tenant and undercount the
    # shared host. The spec connection is privileged, so RLS itself cannot
    # filter rows here; observe the bypass state at query time instead.
    # reserved_agent_memory_bytes is passed so the reserved-memory rescan
    # (its own host-scoped agent_runs load) adds no unrelated samples.
    it "loads the host aggregate with system access even when admission runs tenant-scoped", :tenant_isolation do
      other_account = create(:account)
      other_project = create(:project, account: other_account, created_by: create(:user, account: other_account))
      TenantContext.with_system_access do
        create(:agent_run, :running, project: other_project, container_host: "elguapo",
          external_metadata: requested_resource_metadata(cpu_quota: 200_000, memory_bytes: 2.gigabytes, disk_bytes: 1.gigabyte))
      end

      bypass_states = []
      result = ActiveSupport::Notifications.subscribed(host_aggregate_bypass_observer(bypass_states), "sql.active_record") do
        TenantContext.with(account) do
          described_class.call(user: user, project: project, docker_snapshot: docker_snapshot,
            selected_host: "elguapo", selected_host_limit: 8, reserved_agent_memory_bytes: 12.gigabytes)
        end
      end

      expect(result[:current_host_requested_cpu_quota]).to eq(200_000)
      expect(bypass_states).to all(be(true))
    end

    # @spec CONTAINER-RUNTIME-026
    it "returns a provisioning-rate denial with the next eligible timestamp" do
      travel_to(Time.zone.parse("2026-08-17 12:00:00 UTC")) do
        create_requested_run!(provisioning_started_at: 5.minutes.ago.iso8601)

        allow(Capacity::InfrastructureLimits).to receive(:current).and_return(
          infra_limits.merge(global_provisionings_per_window_limit: 1)
        )

        result = admission_for(host: "local", limit: 8)

        expect(result[:allowed]).to be false
        expect(result[:reason]).to eq("global_provisioning_rate_limit")
        expect(result[:rate_limited_until]).to eq(Time.zone.parse("2026-08-17 12:05:00 UTC"))
        expect(result[:current_global_provisionings_per_window]).to eq(1)
        expect(result[:global_provisionings_per_window_limit]).to eq(1)
      end
    end

    # @spec CONTAINER-RUNTIME-026
    it "filters stale provisioning starts in SQL before loading the window" do
      travel_to(Time.zone.parse("2026-08-17 12:00:00 UTC")) do
        create_requested_run!(provisioning_started_at: 11.minutes.ago.iso8601)
        create_requested_run!(provisioning_started_at: 5.minutes.ago.iso8601)

        statements = []
        subscriber = lambda do |*, payload|
          sql = payload[:sql]
          next unless sql.include?('"agent_runs"."provisioning_started_at"')

          statements << sql
        end

        result = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
          admission_for(host: "local", limit: 8)
        end

        expect(result[:current_global_provisionings_per_window]).to eq(1)
        expect(statements).to include(a_string_including('"agent_runs"."provisioning_started_at"'))
      end
    end

    # @spec CONTAINER-RUNTIME-026
    it "uses the matching account window when returning an account provisioning-rate denial" do
      travel_to(Time.zone.parse("2026-08-17 12:00:00 UTC")) do
        other_account = create(:account)
        other_user = create(:user, account: other_account)
        other_project = create(:project, account: other_account, created_by: other_user)

        create_requested_run_for!(other_project, provisioning_started_at: 9.minutes.ago.iso8601)
        create_requested_run!(provisioning_started_at: 4.minutes.ago.iso8601)

        allow(Capacity::InfrastructureLimits).to receive(:current).and_return(
          infra_limits.merge(
            global_provisionings_per_window_limit: 10,
            account_provisionings_per_window_limit: 1
          )
        )

        result = admission_for(host: "local", limit: 8)

        expect(result[:allowed]).to be false
        expect(result[:reason]).to eq("account_provisioning_rate_limit")
        expect(result[:rate_limited_until]).to eq(Time.zone.parse("2026-08-17 12:06:00 UTC"))
      end
    end

    # @spec CONTAINER-RUNTIME-026
    it "uses the matching project window when returning a project provisioning-rate denial" do
      travel_to(Time.zone.parse("2026-08-17 12:00:00 UTC")) do
        sibling_project = create(:project, account: account, created_by: user)

        create_requested_run_for!(sibling_project, provisioning_started_at: 9.minutes.ago.iso8601)
        create_requested_run!(provisioning_started_at: 3.minutes.ago.iso8601)

        allow(Capacity::InfrastructureLimits).to receive(:current).and_return(
          infra_limits.merge(
            global_provisionings_per_window_limit: 10,
            account_provisionings_per_window_limit: 10,
            project_provisionings_per_window_limit: 1
          )
        )

        result = admission_for(host: "local", limit: 8)

        expect(result[:allowed]).to be false
        expect(result[:reason]).to eq("project_provisioning_rate_limit")
        expect(result[:rate_limited_until]).to eq(Time.zone.parse("2026-08-17 12:07:00 UTC"))
      end
    end

    # @spec CONTAINER-RUNTIME-027
    it "denies when the requested execution disk exceeds the configured maximum" do
      allow(Capacity::InfrastructureLimits).to receive(:current).and_return(
        infra_limits.merge(max_execution_disk_bytes_limit: 1.gigabyte)
      )

      result = described_class.call(
        user: user,
        project: project,
        docker_snapshot: docker_snapshot,
        selected_host: "local",
        selected_host_limit: 8
      )

      expect(result[:allowed]).to be false
      expect(result[:reason]).to eq("execution_disk_limit_exceeded")
      expect(result[:requested_disk_bytes]).to be > 1.gigabyte
      expect(result[:max_execution_disk_bytes_limit]).to eq(1.gigabyte)
    end

    # @spec INFRA-SPEND-002
    it "does not invoke the side-effecting spend guard when execution limits already deny admission" do
      allow(Capacity::InfrastructureLimits).to receive(:current).and_return(
        infra_limits.merge(max_execution_disk_bytes_limit: 1.gigabyte)
      )
      expect(Capacity::InfrastructureSpendGuard).not_to receive(:call)

      result = admission_for(host: "local", limit: 8)

      expect(result[:allowed]).to be false
      expect(result[:reason]).to eq("execution_disk_limit_exceeded")
    end

    # @spec INFRA-SPEND-002
    it "does not invoke the side-effecting spend guard when provisioning is already rate limited" do
      travel_to(Time.zone.parse("2026-08-17 12:00:00 UTC")) do
        create_requested_run!(provisioning_started_at: 5.minutes.ago.iso8601)
        allow(Capacity::InfrastructureLimits).to receive(:current).and_return(
          infra_limits.merge(global_provisionings_per_window_limit: 1)
        )
        expect(Capacity::InfrastructureSpendGuard).not_to receive(:call)

        result = admission_for(host: "local", limit: 8)

        expect(result[:allowed]).to be false
        expect(result[:reason]).to eq("global_provisioning_rate_limit")
      end
    end

    # @spec CONTAINER-RUNTIME-073
    it "applies the user hardware limit independently on another host" do
      user.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 2)
      create(:agent_run, :running, project: project, container_host: "local")
      create(:agent_run, :running, project: project, container_host: "aws-runner-1")

      result = described_class.call(
        user: user,
        project: project,
        selected_host: "elguapo",
        selected_host_limit: 4
      )

      expect(result).to include(allowed: true, user_active_count: 0,
        project_active_count: 0, host_active_count: 0, selected_host: "elguapo")
    end

    # @spec CONTAINER-RUNTIME-073
    it "keeps a saturated local project from consuming remote project slots" do
      user.settings.update!(max_parallel_agents_per_project: 1)
      create(:agent_run, :running, project: project, container_host: "local")

      expect(admission_for(host: "local", limit: 4)).to include(
        allowed: false, reason: "project_hard_ceiling", project_active_count: 1)
      expect(admission_for(host: "elguapo", limit: 4)).to include(
        allowed: true, project_active_count: 0, user_active_count: 0)
    end

    # @spec CONTAINER-RUNTIME-074
    it "retains the tenant owner quota across hosts" do
      account.tenant_setting!.update!(max_concurrent_runs: 1)
      user.settings.update!(max_concurrent_runs: 4)
      create(:agent_run, :running, project: project, container_host: "local")

      expect(admission_for(host: "elguapo", limit: 4)).to include(
        allowed: false, reason: "tenant_user_hard_ceiling", user_active_count: 0,
        tenant_user_active_count: 1, tenant_user_max_concurrent_runs: 1)
    end

    # @spec CONTAINER-RUNTIME-074
    it "retains the account create-PR quota across hosts" do
      account.tenant_setting!.update!(max_concurrent_create_pr_runs: 1)
      create(:agent_run, :running, project: project, container_host: "local", goal: "create_pr")

      result = described_class.call(user: user, project: project, goal: "create_pr",
        selected_host: "elguapo", selected_host_limit: 4, docker_snapshot: docker_snapshot)

      expect(result).to include(allowed: false, reason: "create_pr_hard_ceiling", create_pr_active_count: 1)
    end

    # @spec CONTAINER-RUNTIME-073
    it "charges planned-host reservations to remote hardware before provisioning" do
      user.settings.update!(max_parallel_agents_per_project: 1)
      create(:agent_run, :queued, project: project, temporal_workflow_id: "claimed",
        container_host: nil, external_metadata: { "planned_container_host" => "elguapo" })

      expect(admission_for(host: "elguapo", limit: 4)).to include(
        allowed: false, reason: "project_hard_ceiling", project_active_count: 1)
      expect(admission_for(host: "local", limit: 4)).to include(allowed: true, project_active_count: 0)
    end

    # @spec CONTAINER-RUNTIME-073
    it "keeps legacy unassigned work in the local hardware bucket" do
      user.settings.update!(max_parallel_agents_per_project: 1)
      create(:agent_run, :running, project: project, container_host: nil)

      expect(admission_for(host: "local", limit: 4)).to include(
        allowed: false, reason: "project_hard_ceiling")
      expect(admission_for(host: "elguapo", limit: 4)).to include(allowed: true, project_active_count: 0)
    end

    # @spec CONTAINER-RUNTIME-073
    it "counts declared backend aliases in one project hardware bucket" do
      user.settings.update!(max_parallel_agents_per_project: 1)
      backend = instance_double(Containers::Backends::Base, all_host_identifiers: %w[elguapo elguapo-old],
        remote?: true, backing_storage_observation: { reason: "backing_storage_unsupported" })
      allow(Containers).to receive(:backend_for).and_call_original
      allow(Containers).to receive(:backend_for).with("elguapo").and_return(backend)
      create(:agent_run, :running, project: project, container_host: "elguapo-old")

      expect(admission_for(host: "elguapo", limit: 4)).to include(
        allowed: false, reason: "project_hard_ceiling", project_active_count: 1)
    end

    it "uses account tenant caps when the user has no explicit manual limit" do
      user.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 2)
      allow(user.settings).to receive(:max_concurrent_runs).and_return(nil)
      allow(account).to receive(:tenant_max_concurrent_runs).with(nil).and_return(7)

      result = described_class.call(user: user, project: project)

      expect(result[:effective_max_concurrent_runs]).to eq(7)
    end

    it "does not report a denial reason when optional project and goal caps do not apply" do
      result = described_class.call(user: user, docker_snapshot: docker_snapshot)

      expect(result[:allowed]).to be true
      expect(result[:reason]).to be_nil
    end

    it "uses the latest metric per inflight local run when summing reserved memory" do
      first_run = create(:agent_run, :running, project: project, container_host: Containers::LOCAL_BACKEND_KEY.to_s)
      second_run = create(:agent_run, :running, project: project, container_host: Containers::LOCAL_BACKEND_KEY.to_s)

      create(:container_metric, agent_run: first_run, memory_limit_bytes: 2.gigabytes, recorded_at: 2.minutes.ago)
      create(:container_metric, agent_run: first_run, memory_limit_bytes: 7.gigabytes, recorded_at: 1.minute.ago)
      create(:container_metric, agent_run: second_run, memory_limit_bytes: 1.gigabyte, recorded_at: 2.minutes.ago)
      create(:container_metric, agent_run: second_run, memory_limit_bytes: 5.gigabytes, recorded_at: 1.minute.ago)

      result = described_class.call(user: user, project: project, docker_snapshot: docker_snapshot)

      expect(result[:reserved_agent_memory_bytes]).to eq(12.gigabytes)
      expect(result[:available_memory_bytes]).to eq(8.gigabytes)
      expect(result[:available_slots]).to eq(1)
    end

    it "loads latest container metrics in one batched query" do
      3.times do |i|
        run = create(:agent_run, :running, project: project, container_host: Containers::LOCAL_BACKEND_KEY.to_s)
        create(:container_metric, agent_run: run, memory_limit_bytes: (i + 4).gigabytes, recorded_at: 1.minute.ago)
      end

      queries = capture_queries do
        described_class.call(user: user, project: project, docker_snapshot: docker_snapshot)
      end

      metric_queries = queries.grep(/FROM "container_metrics"/)

      expect(metric_queries.size).to eq(1)
    end

    it "uses provided reserved agent memory bytes without rescanning inflight runs" do
      create(:agent_run, :running, project: project, container_host: Containers::LOCAL_BACKEND_KEY.to_s)

      queries = capture_queries do
        described_class.call(
          user: user,
          project: project,
          docker_snapshot: docker_snapshot,
          reserved_agent_memory_bytes: 8.gigabytes
        )
      end

      expect(queries.grep(/FROM "container_metrics"/)).to be_empty
    end

    it "only reserves local agent headroom that is not already reflected in the Docker snapshot" do
      result = described_class.call(
        user: user,
        project: project,
        docker_snapshot: docker_snapshot.merge(agent_memory_bytes: 6.gigabytes, effective_agent_budget_bytes: 10.gigabytes),
        reserved_agent_memory_bytes: 8.gigabytes
      )

      expect(result[:reserved_agent_memory_bytes]).to eq(8.gigabytes)
      expect(result[:available_memory_bytes]).to eq(8.gigabytes)
      expect(result[:available_slots]).to eq(1)
    end

    it "preserves the manual denial reason when Docker inspection is unavailable" do
      user.settings.update!(max_parallel_agents_per_project: 1)
      create(:agent_run, :running, project: project)

      result = described_class.call(
        user: user,
        project: project,
        docker_snapshot: {
          available: false,
          reason: "docker_timeout",
          snapshot_at: Time.current,
          confidence: "low"
        }
      )

      expect(result[:allowed]).to be false
      expect(result[:reason]).to eq("project_hard_ceiling")
      expect(result[:docker_reason]).to eq("docker_timeout")
      expect(result[:degraded]).to be true
    end

    # @spec CONTAINER-RUNTIME-006
    it "fails closed when Docker sampling times out even if slot ceilings still have room" do
      result = described_class.call(
        user: user,
        project: project,
        docker_snapshot: {
          available: false,
          reason: "container_sampling_budget_exceeded",
          snapshot_at: Time.current,
          confidence: "low",
          docker_memory_bytes: 20.gigabytes,
          agent_container_count: 4,
          agent_memory_bytes: 0
        }
      )

      expect(result[:allowed]).to be false
      expect(result[:reason]).to eq("docker_sampling_budget_exceeded")
      expect(result[:available_slots]).to eq(0)
      expect(result[:reserved_agent_memory_bytes]).to eq(24.gigabytes)
      expect(result[:docker_agent_container_count]).to eq(4)
      expect(result[:docker_reason]).to eq("container_sampling_budget_exceeded")
      expect(result[:degraded]).to be true
    end

    it "supports forcing manual mode for one admission without changing user settings" do
      expect(Capacity::DockerSnapshot).not_to receive(:fetch)

      result = described_class.call(user: user, project: project, mode: "manual")

      expect(result[:mode]).to eq("manual")
      expect(result[:snapshot_available]).to be(false)
    end

    it "annotates capacity_blocked when the matched profile has hit its ceiling" do
      profile = create(:agent_run_resource_profile,
        :project_level,
        account: account,
        project: project,
        runner_key: nil,
        goal: nil,
        sample_count: 8,
        oom_count: 3,
        recommended_memory_limit_bytes: 16.gigabytes)
      profile.update_columns(capacity_blocked: true, capacity_blocked_at: 1.minute.ago)

      # The annotation only fires when Docker memory is the binding
      # constraint, so drive the admission into an insufficient-capacity
      # denial before the lookup runs.
      constrained_snapshot = docker_snapshot.merge(effective_agent_budget_bytes: 4.gigabytes)

      result = described_class.call(user: user, project: project, docker_snapshot: constrained_snapshot)

      expect(result[:allowed]).to be false
      expect(result[:reason]).to eq("insufficient_docker_capacity")
      expect(result[:capacity_blocked]).to be true
      expect(result[:capacity_blocked_profile_level]).to eq("project")
      expect(result[:capacity_blocked_recommended_limit_bytes]).to eq(16.gigabytes)
    end

    it "does not annotate capacity_blocked when the matched profile is not blocked" do
      create(:agent_run_resource_profile,
        :project_level,
        account: account,
        project: project,
        runner_key: nil,
        goal: nil,
        sample_count: 5,
        oom_count: 0,
        recommended_memory_limit_bytes: 4.gigabytes)

      constrained_snapshot = docker_snapshot.merge(effective_agent_budget_bytes: 4.gigabytes)

      result = described_class.call(user: user, project: project, docker_snapshot: constrained_snapshot)

      expect(result[:reason]).to eq("insufficient_docker_capacity")
      expect(result[:capacity_blocked]).to be_nil
    end

    it "skips the capacity-blocked lookup entirely when Docker memory is available" do
      # Allowed admissions must not pay for the Resolve lookup on the hot
      # path; capacity-blocked is only meaningful when memory-constrained.
      expect(AgentRunResourceProfiles::Resolve).not_to receive(:call)

      result = described_class.call(user: user, project: project, docker_snapshot: docker_snapshot)

      expect(result[:allowed]).to be true
      expect(result[:reason]).to be_nil
      expect(result[:capacity_blocked]).to be_nil
    end

    describe "global concurrent execution limit" do
      before do
        allow(Capacity::GlobalLimit).to receive(:max_concurrent_executions).and_return(2)
      end

      it "denies admission when the global limit is reached" do
        2.times { create(:agent_run, :running, project: project) }

        result = described_class.call(user: user, project: project, docker_snapshot: docker_snapshot)

        expect(result[:allowed]).to be false
        expect(result[:reason]).to eq("global_hard_ceiling")
        expect(result[:global_active_count]).to eq(2)
        expect(result[:global_max_concurrent_executions]).to eq(2)
        expect(result[:global_available_slots]).to eq(0)
      end

      it "counts inflight runs from other accounts against the global limit" do
        other_account = create(:account)
        other_user = create(:user, account: other_account)
        other_project = create(:project, account: other_account, created_by: other_user)
        create(:agent_run, :running, project: other_project)
        create(:agent_run, :running, project: project)

        result = described_class.call(user: user, project: project, docker_snapshot: docker_snapshot)

        expect(result[:allowed]).to be false
        expect(result[:reason]).to eq("global_hard_ceiling")
        expect(result[:global_active_count]).to eq(2)
      end

      it "allows admission when the global limit has remaining slots" do
        create(:agent_run, :running, project: project)

        result = described_class.call(user: user, project: project, docker_snapshot: docker_snapshot)

        expect(result[:allowed]).to be true
        expect(result[:global_active_count]).to eq(1)
        expect(result[:global_available_slots]).to eq(1)
      end

      it "distinguishes global_hard_ceiling from user_hard_ceiling" do
        user.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 1)
        create(:agent_run, :running, project: project)

        # Global limit is 2, user limit is 1 — user is the binding constraint
        result = described_class.call(user: user, project: project)

        expect(result[:allowed]).to be false
        expect(result[:reason]).to eq("user_hard_ceiling")
      end

      it "distinguishes global_hard_ceiling from host_hard_ceiling" do
        create(:agent_run, :running, project: project, container_host: "elguapo")
        create(:agent_run, :running, project: project, container_host: "aws-1")

        # Global limit is 2 (exhausted), host elguapo has limit 4 (1 used)
        result = described_class.call(
          user: user, project: project, docker_snapshot: docker_snapshot,
          selected_host: "elguapo", selected_host_limit: 4
        )

        expect(result[:allowed]).to be false
        expect(result[:reason]).to eq("global_hard_ceiling")
      end
    end

    describe "global limit in manual mode" do
      before do
        user.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 10)
        allow(Capacity::GlobalLimit).to receive(:max_concurrent_executions).and_return(2)
      end

      it "denies when global limit is reached even in manual mode" do
        2.times { create(:agent_run, :running, project: project) }

        result = described_class.call(user: user, project: project)

        expect(result[:allowed]).to be false
        expect(result[:reason]).to eq("global_hard_ceiling")
        expect(result[:mode]).to eq("manual")
      end
    end

    describe "global limit does not affect Docker auto mode when below ceiling" do
      it "allows admission in auto mode with a high global limit" do
        allow(Capacity::GlobalLimit).to receive(:max_concurrent_executions).and_return(50)

        result = described_class.call(user: user, project: project, docker_snapshot: docker_snapshot)

        expect(result[:allowed]).to be true
        expect(result[:mode]).to eq("auto")
        expect(result[:snapshot_available]).to be true
      end
    end

    describe "global limit disabled" do
      before do
        # 0 disables the global ceiling (consistent with GlobalLimit.enabled?
        # and the per-host "0 means unlimited" convention), so dispatch must
        # not be blocked even when inflight runs exist.
        allow(Capacity::GlobalLimit).to receive(:max_concurrent_executions).and_return(0)
      end

      it "does not block dispatch and reports nil available slots" do
        create(:agent_run, :running, project: project)

        result = described_class.call(user: user, project: project, docker_snapshot: docker_snapshot)

        expect(result[:allowed]).to be true
        expect(result[:reason]).to be_nil
        expect(result[:global_available_slots]).to be_nil
        expect(result[:global_max_concurrent_executions]).to eq(0)
      end

      it "does not raise in manual mode when the global ceiling is disabled" do
        user.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 10)
        create(:agent_run, :running, project: project)

        result = described_class.call(user: user, project: project)

        expect(result[:allowed]).to be true
        expect(result[:mode]).to eq("manual")
        expect(result[:global_available_slots]).to be_nil
      end
    end

    # @spec INFRA-SPEND-001
    it "denies admission when projected infrastructure spend breaches a threshold" do
      allow(Capacity::InfrastructureSpendGuard).to receive(:call).and_return(
        allowed: false,
        reason: "project_infra_spend_hourly_limit_exceeded",
        rate_limited_until: Time.zone.parse("2026-08-17 13:00:00 UTC"),
        spend_scope: "project",
        spend_period: "hourly",
        spend_action: "park",
        current_spend_cents: 90,
        projected_spend_cents: 120,
        infra_spend_limit_cents: 100
      )

      result = admission_for(host: "local", limit: 8)

      expect(result[:allowed]).to be(false)
      expect(result[:reason]).to eq("project_infra_spend_hourly_limit_exceeded")
      expect(result[:available_slots]).to eq(0)
      expect(result[:rate_limited_until]).to eq(Time.zone.parse("2026-08-17 13:00:00 UTC"))
      expect(result[:spend_scope]).to eq("project")
      expect(result[:projected_spend_cents]).to eq(120)
      expect(result[:infra_spend_limit_cents]).to eq(100)
    end

    # @spec INFRA-SPEND-001
    it "previews infrastructure spend without invoking the side-effecting guard" do
      expect(Capacity::InfrastructureSpendGuard).to receive(:preview).and_return(
        allowed: false,
        reason: "project_infra_spend_hourly_limit_exceeded",
        rate_limited_until: Time.zone.parse("2026-08-17 13:00:00 UTC")
      )
      expect(Capacity::InfrastructureSpendGuard).not_to receive(:call)

      result = described_class.preview(
        user: user,
        project: project,
        docker_snapshot: docker_snapshot,
        selected_host: "local",
        selected_host_limit: 8
      )

      expect(result[:allowed]).to be(false)
      expect(result[:reason]).to eq("project_infra_spend_hourly_limit_exceeded")
    end
  end
end
