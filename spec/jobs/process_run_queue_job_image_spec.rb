# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProcessRunQueueJob do
  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, account: account) }
  let(:project) { create(:project, account: account, created_by: user) }
  let(:backend) { Containers::Backends::LocalDocker.new }
  let(:available_bytes) { 10.gigabytes }
  let(:build_request) do
    record = build(:review_dependency_build, project: project, user: user,
      container_host: backend.identifier, status: "pending_admission",
      receipt: { "limits" => ReviewDependencyBuild::LIMITS, "attempt_consumed" => false })
    record.dependency_key = ReviewDependencyImages::Manifest.new(record.manifest).key
    record.tap(&:save!)
  end
  let!(:reservation) { create(:execution_reservation, review_dependency_build: build_request) }
  let(:snapshot) do
    instance_double(Capacity::DockerSnapshot::Snapshot,
      fresh?: true, degraded?: false, backing_storage_available?: true,
      backing_storage_available_bytes: 16.gigabytes, available_memory_bytes: available_bytes,
      to_run_admission_h: { available: true, effective_agent_budget_bytes: available_bytes,
        agent_memory_bytes: 0, agent_container_count: 0, docker_memory_bytes: 32.gigabytes,
        snapshot_at: Time.current, confidence: 1.0 })
  end

  before do
    FeatureFlags.enable!(:central_execution_admission, project: project)
    FeatureFlags.enable!(:prepared_review_dependency_builds, project: project)
    user.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 4,
      max_parallel_agents_per_project: 2)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("PAID_DOCKER_BACKING_STORE_PROBE_PATH").and_return(nil)
    allow(Containers).to receive(:backend).and_return(backend)
    allow(Containers).to receive(:backend_for).and_call_original
    allow(Containers).to receive(:backend_for).with(backend.identifier).and_return(backend)
    allow(Capacity::DockerSnapshot).to receive_messages(call: snapshot, fetch: snapshot.to_run_admission_h)
    allow(backend).to receive(:get_image).with(build_request.base_image)
      .and_return(double("DockerImage", id: build_request.base_image, info: { "Architecture" => "arm64" })) # rubocop:disable RSpec/VerifiedDoubles
  end

  # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-009
  it "admits and dispatches the image from the shared queue without an agent candidate" do
    described_class.new.perform

    expect(reservation.reload.state).to eq("admitted")
    expect(reservation.dispatch_job_id).to be_present
    expect(reservation.started_at).to be_nil
    expect(reservation.execution_deadline_at).to be_nil
    expect(build_request.reload.status).to eq("queued")
    expect(BuildReviewDependencyImageJob).to have_been_enqueued.with(build_request.id, reservation.id, reservation.generation).once
  end

  context "when the image's reviewed profile cannot yet fit" do
    let(:available_bytes) { 2.gigabytes }

    # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-009
    it "retains one waiting promise without delivering or consuming the attempt" do
      described_class.new.perform

      expect(reservation.reload.state).to eq("waiting")
      expect(build_request.reload.status).to eq("pending_admission")
      expect(build_request.receipt["attempt_consumed"]).not_to be(true)
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
    end
  end

  # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-009
  it "preserves one dispatch identity across repeated queue passes" do
    described_class.new.perform
    dispatch_id = reservation.reload.dispatch_job_id
    described_class.new.perform

    expect(reservation.reload.dispatch_job_id).to eq(dispatch_id)
    expect(reservation.state).to eq("admitted")
    expect(BuildReviewDependencyImageJob).to have_been_enqueued.with(build_request.id, reservation.id, reservation.generation).once
    expect(ReviewDependencyBuild.count).to eq(1)
    expect(ExecutionReservation.count).to eq(1)
  end

  # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-006
  it "recovers a lost unstarted delivery without renewing the request or accepting its old job" do
    described_class.new.perform
    reservation.reload
    original_job_id = reservation.dispatch_job_id
    original_expiry = reservation.reload.request_expires_at

    travel 6.minutes do
      described_class.new.perform
    end

    expect(reservation.reload.state).to eq("admitted")
    expect(reservation.dispatch_job_id).not_to eq(original_job_id)
    expect(reservation.request_expires_at).to eq(original_expiry)
    expect(reservation.started_at).to be_nil
    expect(build_request.reload.receipt["attempt_consumed"]).to be(false)
    expect(BuildReviewDependencyImageJob).to have_been_enqueued.exactly(2).times

    allow(ReviewDependencyImages::Build).to receive(:call)
    old_delivery = BuildReviewDependencyImageJob.new(build_request.id, reservation.id, reservation.generation)
    old_delivery.job_id = original_job_id
    old_delivery.perform(*old_delivery.arguments)

    expect(ReviewDependencyImages::Build).not_to have_received(:call)
  end

  # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-006
  it "stops lost-delivery recovery at its fixed retry bound without renewing approval" do
    described_class.new.perform
    original_expiry = reservation.reload.request_expires_at

    4.times do
      travel 6.minutes
      described_class.new.perform
    end

    expect(reservation.reload).to have_attributes(state: "cancelled",
      defer_reason: "dispatch_delivery_exhausted", request_expires_at: original_expiry,
      started_at: nil, execution_deadline_at: nil)
    expect(build_request.reload.status).to eq("deferred")
    expect(build_request.receipt.fetch("dispatch_recoveries").size).to eq(3)
    expect(build_request.receipt["attempt_consumed"]).to be(false)
    expect(BuildReviewDependencyImageJob).to have_been_enqueued.exactly(4).times
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
  it "does not recover an unstarted delivery over an unresolved container creation intent" do
    described_class.new.perform
    original_job_id = reservation.reload.dispatch_job_id
    build_request.reload.update!(receipt: build_request.receipt.merge("container_name" => "possibly-created-image"))

    travel 6.minutes do
      described_class.new.perform
    end

    expect(reservation.reload.state).to eq("admitted")
    expect(reservation.dispatch_job_id).to eq(original_job_id)
    expect(ReviewDependencyBuild.active).to include(build_request)
    expect(BuildReviewDependencyImageJob).to have_been_enqueued.once
  end

  # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-006
  it "settles an expired waiting request without retaining its host promise" do
    reservation.update!(state: "waiting")

    travel_to(reservation.request_expires_at + 1.second) do
      described_class.new.perform
    end

    expect(reservation.reload.state).to eq("expired")
    expect(reservation.cleanup_verified_at).to be_present
    expect(build_request.reload.status).to eq("deferred")
    expect(build_request.receipt["attempt_consumed"]).to be(false)
    expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
  end

  # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-006
  it "parks an already waiting request without holding capacity while its account is paused" do
    reservation.update!(state: "waiting")
    original_expiry = reservation.reload.request_expires_at
    account.update!(scheduler_paused_at: Time.current)

    described_class.new.perform

    expect(reservation.reload.state).to eq("requested")
    expect(reservation.request_expires_at).to eq(original_expiry)
    expect(build_request.reload.status).to eq("pending_admission")
    expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
  end

  %i[project account].each do |scope|
    # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-009
    it "parks an image request while #{scope} scheduling is paused" do
      public_send(scope).update!(scheduler_paused_at: Time.current)

      described_class.new.perform

      expect(reservation.reload.state).to eq("requested")
      expect(build_request.reload.status).to eq("pending_admission")
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
    end
  end

  # @spec EXECUTION-ADMISSION-006
  it "settles an unstarted request after its actor is deleted without using a replacement owner" do
    create(:user, :owner, account: account)
    user.destroy!

    expect { described_class.new.perform }.not_to raise_error

    expect(reservation.reload.state).to eq("cancelled")
    expect(reservation.user_id).to be_nil
    expect(reservation.completed_at).to be_present
    expect(build_request.reload.receipt["attempt_consumed"]).to be(false)
    expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
  end

  context "when the requested image profile is unsupported" do
    let!(:reservation) do
      create(:execution_reservation, review_dependency_build: build_request, profile_version: 2)
    end

    # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-006
    it "settles the unspent request as unavailable without crashing the queue" do
      expect { described_class.new.perform }.not_to raise_error

      expect(reservation.reload.state).to eq("cancelled")
      expect(reservation.defer_reason).to include("profile")
      expect(build_request.reload.receipt["attempt_consumed"]).to be(false)
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
    end
  end

  context "when an agent and an image compete" do
    before do
      allow(Containers::BackendScheduler).to receive(:call).and_return(
        Containers::BackendScheduler::Result.new(candidate_hosts: [ "local" ],
          fallback_policy: "disabled", selection_source: "default", requested_host: "local",
          requirements_error: nil, compatibility_failures: {}, health_failures: {}))
    end

    def native_candidate(created_at:, candidate_project: project, candidate_user: user)
      create(:agent_run, project: candidate_project, initiating_user: candidate_user, synthetic: true,
        agent_type: "internal_agent", goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL,
        trigger_type: "manual", base_commit_sha: "a" * 40, created_at: created_at,
        external_metadata: {
          "requested_resources" => { "cpu_quota" => 100_000, "memory_bytes" => 1.gigabyte, "disk_bytes" => 1.gigabyte },
          TechnicalPrerequisites::RECIPE_KEY => {
            "source_kind" => "project_revision", "source_run_id" => nil,
            "command" => "true", "commit_sha" => "a" * 40
          }
        })
    end

    def image_request_for_other_account
      other_account = create(:account)
      other_user = create(:user, :owner, account: other_account)
      other_project = create(:project, account: other_account, created_by: other_user)
      other_user.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 4,
        max_parallel_agents_per_project: 2)
      FeatureFlags.enable!(:central_execution_admission, project: other_project)
      FeatureFlags.enable!(:prepared_review_dependency_builds, project: other_project)
      newer_build = create(:review_dependency_build, project: other_project, user: other_user,
        status: "pending_admission", receipt: { "limits" => ReviewDependencyBuild::LIMITS,
          "attempt_consumed" => false })
      newer_build.update!(dependency_key: ReviewDependencyImages::Manifest.new(newer_build.manifest).key)
      [ newer_build, create(:execution_reservation, review_dependency_build: newer_build,
        requested_at: Time.current, request_expires_at: 59.minutes.from_now) ]
    end

    # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-006
    it "rejects changed image source without aborting admission of another eligible agent" do
      build_request.update!(manifest: build_request.manifest.merge("recipe" => "b" * 64))
      agent = native_candidate(created_at: reservation.requested_at + 1.second)

      expect { described_class.new.perform }.not_to raise_error

      expect(reservation.reload.state).to eq("cancelled")
      expect(reservation.cleanup_verified_at).to be_present
      expect(agent.reload.status).to eq("running")
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
    end

    # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-006
    it "releases a controlled image's waiting promise without blocking another project" do
      reservation.update!(state: "waiting")
      original_expiry = reservation.reload.request_expires_at
      create(:execution_control, scope: "project", project: project, enabled: true)
      other_project = create(:project, account: account, created_by: user)
      agent = native_candidate(created_at: reservation.requested_at + 1.second,
        candidate_project: other_project)

      expect { described_class.new.perform }.not_to raise_error

      expect(reservation.reload).to have_attributes(state: "requested", request_expires_at: original_expiry)
      expect(reservation.defer_reason).to include("execution control")
      expect(agent.reload.status).to eq("running")
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
    end

    # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-009
    it "hands an unstarted waiting claim to the image selected by shared fairness" do
      reservation.update!(state: "waiting")
      original_expiry = reservation.reload.request_expires_at
      native_candidate(created_at: 2.minutes.ago).update!(status: "running")
      newer_build, newer = image_request_for_other_account
      newer_expiry = newer.reload.request_expires_at

      expect { described_class.new.perform }.not_to raise_error

      expect(newer.reload).to have_attributes(state: "admitted", request_expires_at: newer_expiry)
      expect(reservation.reload).to have_attributes(state: "requested", request_expires_at: original_expiry, started_at: nil)
      expect(BuildReviewDependencyImageJob).to have_been_enqueued
        .with(newer_build.id, newer.id, newer.generation).once
    end

    # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-009
    it "includes an active image in agent-only fair-share ordering" do
      stub_const("ProcessRunQueueJob::MAX_STARTS_PER_PERFORM", 1)
      build_request.update!(status: "running")
      other_account = create(:account)
      other_user = create(:user, :owner, account: other_account)
      other_project = create(:project, account: other_account, created_by: other_user)
      other_user.settings.update!(run_concurrency_mode: "manual", max_concurrent_runs: 4,
        max_parallel_agents_per_project: 2)
      [ account, other_account ].each do |candidate_account|
        setting = candidate_account.tenant_setting || candidate_account.build_tenant_setting
        setting.update!(queue_fairness_mode: "fair_share")
      end
      older = native_candidate(created_at: 2.minutes.ago)
      newer = native_candidate(created_at: 1.minute.ago,
        candidate_project: other_project, candidate_user: other_user)

      described_class.new.perform

      expect(newer.reload.status).to eq("running")
      expect(older.reload.status).to eq("queued")
      expect(build_request.reload.status).to eq("running")
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
    end

    # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-009
    it "serves the older image before a newer agent in the same manual priority band" do
      user.settings.update!(max_parallel_agents_per_project: 1)
      agent = native_candidate(created_at: reservation.requested_at + 1.second)

      described_class.new.perform

      expect(reservation.reload.state).to eq("admitted")
      expect(agent.reload.status).to eq("queued")
      expect(TechnicalPrerequisiteValidationJob).not_to have_been_enqueued
      expect(BuildReviewDependencyImageJob).to have_been_enqueued.once
    end

    # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-009
    it "charges an admitted image to the same-pass project provisioning window" do
      limits = Capacity::InfrastructureLimits.current.merge(project_provisionings_per_window_limit: 1)
      allow(Capacity::InfrastructureLimits).to receive(:current).and_return(limits)
      agent = native_candidate(created_at: reservation.requested_at + 1.second)

      described_class.new.perform

      expect(reservation.reload.state).to eq("admitted")
      expect(agent.reload.status).to eq("rate_limited")
      expect(agent.external_metadata["capacity_park_reason"]).to eq("project_provisioning_rate_limit")
      expect(agent.rate_limited_until).to be > Time.current
      expect(BuildReviewDependencyImageJob).to have_been_enqueued.once
      expect(TechnicalPrerequisiteValidationJob).not_to have_been_enqueued
    end

    context "when only the smaller agent currently fits" do
      let(:available_bytes) { 2.gigabytes }

      # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-009
      it "accumulates the older image's headroom instead of refilling with the newer agent" do
        agent = native_candidate(created_at: reservation.requested_at + 1.second)

        described_class.new.perform

        expect(reservation.reload.state).to eq("waiting")
        expect(agent.reload.status).to eq("queued")
        expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
        expect(TechnicalPrerequisiteValidationJob).not_to have_been_enqueued
      end
    end

    # @spec EXECUTION-ADMISSION-002
    it "does not grant images a permanent priority over an older agent" do
      user.settings.update!(max_parallel_agents_per_project: 1)
      agent = native_candidate(created_at: reservation.requested_at - 1.minute)

      described_class.new.perform

      expect(agent.reload.status).to eq("running")
      expect(build_request.reload.status).to eq("pending_admission")
      expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
      expect(TechnicalPrerequisiteValidationJob).to have_been_enqueued.once
    end
  end
end
