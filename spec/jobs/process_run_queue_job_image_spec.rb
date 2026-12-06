# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProcessRunQueueJob do
  let(:project) { create(:project) }
  let(:user) { project.effective_owner }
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
end
