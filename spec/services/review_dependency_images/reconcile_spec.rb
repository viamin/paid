# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::Reconcile do # @spec CONTAINER-RUNTIME-064 CONTAINER-RUNTIME-065
  let(:record) { create(:review_dependency_build, status: "running", started_at: 50.minutes.ago, container_id: "owned-expired-build") }
  let(:backend) { Containers::Backends::LocalDocker.new }

  # @spec EXECUTION-ADMISSION-006
  it "settles the scheduler owner after independently verifying expired build cleanup" do
    reservation = create(:execution_reservation, review_dependency_build: record,
      requested_at: record.started_at - 1.minute, request_expires_at: record.started_at + 59.minutes)
    reservation.update!(state: "waiting")
    reservation.update!(state: "admitted", admitted_at: record.started_at, dispatch_job_id: SecureRandom.uuid)
    reservation.update!(state: "running", started_at: record.started_at,
      execution_deadline_at: record.started_at + 2700.seconds)
    allow(backend).to receive(:get_container).with(record.container_id)
      .and_raise(Docker::Error::NotFoundError.new("gone"))

    described_class.call(build: record, user: record.user, backend: backend)

    expect(record.reload.receipt["cleanup_verified"]).to be(true)
    expect(reservation.reload.state).to eq("released")
    expect(reservation.cleanup_verified_at).to be_present
  end

  # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-009
  it "does not exhaust an unstarted scheduler request through legacy reconciliation" do
    pending = create(:review_dependency_build, status: "pending_admission",
      receipt: { "attempt_consumed" => false, "limits" => ReviewDependencyBuild::LIMITS })
    create(:execution_reservation, review_dependency_build: pending)
    before = pending.attributes
    expect(backend).not_to receive(:get_container)

    expect {
      described_class.call(build: pending, user: pending.user, backend: backend)
    }.to raise_error(ArgumentError, /scheduler/)
    expect(pending.reload.attributes).to eq(before)
  end

  it "preserves a cleaned-up unspent deferral without querying the daemon" do
    record.update!(status: "deferred", receipt: record.receipt.merge("cleanup_verified" => true, "attempt_consumed" => false, "failure" => "enqueue_failed"))
    expect(backend).not_to receive(:get_container)
    described_class.call(build: record, user: record.user, backend: backend)
    expect(record.reload.status).to eq("deferred")
    expect(record.receipt).to include("attempt_consumed" => false, "failure" => "enqueue_failed")
  end

  it "verifies deferred cleanup without consuming its execution attempt" do
    record.update!(status: "deferred", receipt: record.receipt.merge("cleanup_verified" => false, "attempt_consumed" => false, "failure" => "capacity_deferred_before_execution"))
    allow(backend).to receive(:get_container).and_raise(Docker::Error::NotFoundError.new("gone"))
    described_class.call(build: record, user: record.user, backend: backend)
    expect(record.reload.status).to eq("deferred")
    expect(record.receipt).to include("cleanup_verified" => true, "attempt_consumed" => false, "failure" => "capacity_deferred_before_execution")
  end

  [ 900, 1800 ].each do |original_ceiling|
    it "retains an expired #{original_ceiling}s ceiling after a configured increase" do
      record.update!(started_at: 35.minutes.ago, receipt: record.receipt.deep_merge("limits" => { "timeout_seconds" => original_ceiling }))
      allow(backend).to receive(:get_container).and_raise(Docker::Error::NotFoundError.new("gone"))
      described_class.call(build: record, user: record.user, backend: backend)
      expect(record.reload.status).to eq("failed")
      expect(record.receipt.dig("limits", "timeout_seconds")).to eq(original_ceiling)
    end
  end

  it "releases an expired reservation only after independent absence evidence" do
    allow(backend).to receive(:get_container).with(record.container_id).and_raise(Docker::Error::NotFoundError.new("gone"))
    expect(backend).not_to receive(:create_container)
    described_class.call(build: record, user: record.user, backend: backend)
    expect(record.reload.status).to eq("failed")
    expect(record.receipt).to include("cleanup_verified" => true, "failure" => "exhausted_attempt_reconciled")
  end

  it "does not disturb work still within its admitted deadline" do
    record.update!(started_at: Time.current)
    expect(backend).not_to receive(:get_container)
    expect { described_class.call(build: record, user: record.user, backend: backend) }.to raise_error(ArgumentError, /deadline/)
  end

  it "uses the latest confirmed queue time for a requeued deferral" do
    record.update!(status: "queued", created_at: 1.day.ago, started_at: nil,
      receipt: { "queued_at" => Time.current.utc.iso8601(6), "cleanup_verified" => true, "attempt_consumed" => false })
    expect(backend).not_to receive(:get_container)
    expect { described_class.call(build: record, user: record.user, backend: backend) }.to raise_error(ArgumentError, /deadline/)
  end

  it "releases an expired queued reservation even when a prior deferral verified cleanup" do
    record.update!(status: "queued", created_at: 1.day.ago, started_at: nil, container_id: nil,
      receipt: { "queued_at" => 50.minutes.ago.utc.iso8601(6), "cleanup_verified" => true, "attempt_consumed" => false })
    described_class.call(build: record, user: record.user, backend: backend)
    expect(record.reload.status).to eq("failed")
  end
end
