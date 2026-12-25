# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReconcileImageExecutionsJob do
  let(:started_at) { 1.hour.ago }
  let(:image_build) do
    create(:review_dependency_build, status: "running", started_at: started_at,
      container_id: "expired-owned-image", receipt: { "limits" => ReviewDependencyBuild::LIMITS,
        "attempt_consumed" => true, "ownership_token" => "a" * 32 })
  end
  let!(:reservation) do
    record = create(:execution_reservation, review_dependency_build: image_build,
      requested_at: started_at - 1.second, request_expires_at: started_at + 59.minutes)
    record.update!(state: "waiting")
    record.update!(state: "admitted", admitted_at: started_at, dispatch_job_id: SecureRandom.uuid)
    record.tap do |entry|
      entry.update!(state: "running", started_at: started_at,
        execution_deadline_at: started_at + 2700.seconds)
    end
  end
  let(:backend) { Containers::Backends::LocalDocker.new }

  before do
    allow(Containers).to receive(:backend_for).with(image_build.container_host).and_return(backend)
    allow(backend).to receive(:get_container).and_raise(Docker::Error::NotFoundError, "gone")
    allow(backend).to receive(:create_container)
  end

  # @spec EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-007
  it "reconciles an expired owner without executing or renewing the attempt" do
    deadline = reservation.reload.execution_deadline_at

    described_class.new.perform

    expect(reservation.reload).to have_attributes(state: "released", execution_deadline_at: deadline)
    expect(reservation.cleanup_verified_at).to be_present
    expect(image_build.reload.receipt["cleanup_verified"]).to be(true)
    expect(backend).not_to have_received(:create_container)
  end

  # @spec EXECUTION-ADMISSION-006
  it "can clean an expired attempt after its original actor is removed" do
    image_build.update!(user: nil)

    described_class.new.perform

    expect(reservation.reload.state).to eq("released")
    expect(backend).not_to have_received(:create_container)
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
  it "retains uncertain ownership and bounds automatic cleanup retries" do
    allow(backend).to receive(:get_container).and_raise(Docker::Error::ServerError, "unavailable")

    described_class.new.perform
    described_class.new.perform
    expect(image_build.reload.receipt.fetch("automatic_cleanup_attempts")).to eq(1)
    3.times do
      travel 2.minutes
      described_class.new.perform
    end

    expect(image_build.reload.receipt.fetch("automatic_cleanup_attempts")).to eq(3)
    expect(reservation.reload.state).to eq("cleanup_pending")
    expect(reservation.cleanup_verified_at).to be_nil
    expect(ReviewDependencyBuild.active).to include(image_build)
    expect(backend).to have_received(:get_container).exactly(3).times
  end

  context "when within the execution deadline" do
    let(:started_at) { 10.seconds.ago }

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
    it "reconciles a failed known-container cleanup before the execution deadline" do
      reservation.update!(state: "cleanup_pending")
      image_build.update!(status: "failed", completed_at: Time.current,
        receipt: image_build.receipt.merge("cleanup_verified" => false))
      deadline = reservation.reload.execution_deadline_at

      described_class.new.perform

      expect(reservation.reload).to have_attributes(state: "released", execution_deadline_at: deadline)
      expect(reservation.cleanup_verified_at).to be_present
      expect(image_build.reload.receipt.fetch("automatic_cleanup_attempts")).to eq(1)
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
    it "retains a failed name-only creation intent until its original deadline" do
      reservation.update!(state: "cleanup_pending")
      image_build.update!(status: "failed", completed_at: Time.current, container_id: nil,
        receipt: image_build.receipt.merge("cleanup_verified" => false, "container_name" => "uncertain-create"))

      described_class.new.perform

      expect(reservation.reload.state).to eq("cleanup_pending")
      expect(reservation.cleanup_verified_at).to be_nil
      expect(backend).not_to have_received(:get_container)
    end

    # @spec EXECUTION-ADMISSION-006
    it "leaves a live owner and its resource untouched" do
      described_class.new.perform

      expect(reservation.reload.state).to eq("running")
      expect(backend).not_to have_received(:get_container)
    end
  end

  # @spec EXECUTION-ADMISSION-007
  it "registers bounded reconciliation using its reviewed latency queue" do
    expect(Rails.application.config.good_job.cron.fetch(:reconcile_image_executions))
      .to include(class: "ReconcileImageExecutionsJob")
    expect(described_class.new.queue_name).to eq("within_5_minutes")
    expect(described_class.perform_timeout).to eq(60)
  end
end
