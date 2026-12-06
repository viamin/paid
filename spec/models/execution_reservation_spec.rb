# frozen_string_literal: true

require "rails_helper"

RSpec.describe ExecutionReservation do
  let(:source) { create(:review_dependency_build, status: "pending_admission") }
  let(:requested_at) { Time.current }
  let(:attributes) do
    { account: source.account, project: source.project, user: source.user,
      review_dependency_build: source, kind: "review_dependency_image",
      capacity_class: "background", profile_name: "review_dependency_image", profile_version: 1,
      generation: 1, priority: 0, container_host: "local", source_identity: source.dependency_key,
      idempotency_key: "image:#{source.id}:1", cpu_quota: 100_000, memory_bytes: 3.gigabytes,
      disk_bytes: 3.gigabytes, concurrency_units: 1, pids_limit: 128, execution_timeout_seconds: 2700,
      requested_at: requested_at, request_expires_at: requested_at + 1.hour }
  end

  # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-003
  it "persists one unreserved typed request without consuming source capacity" do
    reservation = described_class.create!(attributes)

    expect(reservation.state).to eq("requested")
    expect(reservation.execution_owner).to eq(source)
    expect(reservation.requested_resources).to include(memory_bytes: 3.gigabytes, cpu_quota: 100_000)
    expect(ReviewDependencyBuild.active_count).to eq(0)
    expect(source.destroy).to be(false)
  end

  # @spec EXECUTION-ADMISSION-001
  it "rejects a mismatched tenant and a second execution owner" do
    foreign = create(:project)
    reservation = described_class.new(attributes.merge(project: foreign))
    expect(reservation).not_to be_valid

    reservation = described_class.new(attributes.merge(agent_run: create(:agent_run, project: source.project)))
    expect(reservation).not_to be_valid
  end

  # @spec EXECUTION-ADMISSION-003
  it "rejects requests beyond the image queue bound" do
    reservation = described_class.new(attributes.merge(request_expires_at: 2.hours.from_now))

    expect(reservation).not_to be_valid
    expect(reservation.errors[:request_expires_at]).not_to be_empty
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
  it "does not skip admission or reopen a settled request" do
    reservation = described_class.create!(attributes)
    expect(reservation.update(state: "running", started_at: Time.current,
      execution_deadline_at: 45.minutes.from_now)).to be(false)
    reservation.reload.update!(state: "cancelled", completed_at: Time.current)

    expect(reservation.update(state: "requested")).to be(false)
    expect(reservation.destroy).to be(false)
  end

  # @spec EXECUTION-ADMISSION-006
  it "retains ownership until cleanup is verified after execution starts" do
    reservation = described_class.create!(attributes)
    reservation.update!(state: "waiting")
    reservation.update!(state: "admitted", admitted_at: Time.current)
    reservation.update!(state: "running", started_at: Time.current, execution_deadline_at: 45.minutes.from_now)
    reservation.update!(state: "cleanup_pending")

    expect(reservation.update(state: "released", completed_at: Time.current)).to be(false)
    reservation.cleanup_verified_at = Time.current
    expect(reservation.save).to be(true)
  end

  # @spec EXECUTION-ADMISSION-003
  it "cannot extend a clock after execution starts" do
    reservation = described_class.create!(attributes)
    reservation.update!(state: "waiting")
    reservation.update!(state: "admitted", admitted_at: Time.current)
    reservation.update!(state: "running", started_at: Time.current, execution_deadline_at: 45.minutes.from_now)

    expect(reservation.update(execution_deadline_at: 2.hours.from_now)).to be(false)
  end

  # @spec EXECUTION-ADMISSION-001
  it "hides another tenant's reservation through database row security" do
    reservation = described_class.create!(attributes)
    other_account = create(:account)

    TenantContext.with(other_account) do
      expect(described_class.where(id: reservation.id)).not_to exist
    end
  end

  # @spec EXECUTION-ADMISSION-001
  it "rejects a cross-tenant owner even when model validation is bypassed" do
    other_account = create(:account)
    reservation = described_class.new(attributes.merge(account: other_account))

    expect {
      described_class.transaction(requires_new: true) { reservation.save!(validate: false) }
    }.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
  end

  # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-006
  it "prevents reassignment of a source that already owns admission history" do
    described_class.create!(attributes)
    other_project = create(:project, account: source.account)

    expect {
      source.class.transaction(requires_new: true) { source.update_columns(project_id: other_project.id) }
    }.to raise_error(ActiveRecord::InvalidForeignKey)
  end

  # @spec EXECUTION-ADMISSION-002
  it "allows only one waiting claim per physical host and capacity class" do
    first = described_class.create!(attributes)
    first.update!(state: "waiting")
    second = create(:execution_reservation)

    expect {
      described_class.transaction(requires_new: true) { second.update!(state: "waiting") }
    }.to raise_error(ActiveRecord::RecordNotUnique)
  end
end
