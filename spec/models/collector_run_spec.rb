# frozen_string_literal: true

require "rails_helper"

RSpec.describe CollectorRun do
  describe "associations" do
    it { is_expected.to belong_to(:project_version) }
    it { is_expected.to have_many(:knowledge_artifacts).dependent(:destroy) }
  end

  describe "validations" do
    subject { build(:collector_run) }

    it { is_expected.to validate_presence_of(:collector_type) }
    it { is_expected.to validate_length_of(:collector_type).is_at_most(100) }
    it { is_expected.to validate_presence_of(:status) }
    it { is_expected.to validate_inclusion_of(:status).in_array(described_class::STATUSES) }

    it "enforces uniqueness of collector_type per project_version at the database level" do
      existing = create(:collector_run)
      duplicate = build(:collector_run,
        project_version: existing.project_version,
        collector_type: existing.collector_type)
      expect { duplicate.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  describe "scopes" do
    let!(:completed_run) { create(:collector_run, :completed) }
    let!(:failed_run) { create(:collector_run, :failed) }
    let!(:pending_run) { create(:collector_run) }

    describe ".completed" do
      it "returns completed runs" do
        expect(described_class.completed).to contain_exactly(completed_run)
      end
    end

    describe ".failed" do
      it "returns failed runs" do
        expect(described_class.failed).to contain_exactly(failed_run)
      end
    end

    describe ".by_status" do
      it "returns runs with matching status" do
        expect(described_class.by_status("pending")).to contain_exactly(pending_run)
      end
    end

    describe ".skipped" do
      let!(:skipped_run) { create(:collector_run, :skipped) }

      it "returns skipped runs" do
        expect(described_class.skipped).to contain_exactly(skipped_run)
      end
    end
  end

  describe "#mark_running!" do
    it "transitions to running with started_at" do
      run = create(:collector_run)
      run.mark_running!

      expect(run.status).to eq("running")
      expect(run.started_at).to be_present
    end

    it "clears stale fields from a previous run" do
      run = create(:collector_run, :failed)
      expect(run.error_message).to be_present
      expect(run.completed_at).to be_present

      run.mark_running!

      expect(run.completed_at).to be_nil
      expect(run.duration_ms).to be_nil
      expect(run.artifacts_count).to be_nil
      expect(run.error_message).to be_nil
    end
  end

  describe "#mark_completed!" do
    it "transitions to completed with duration and count" do
      run = create(:collector_run, :running)
      run.mark_completed!(count: 5)

      expect(run.status).to eq("completed")
      expect(run.completed_at).to be_present
      expect(run.duration_ms).to be_present
      expect(run.artifacts_count).to eq(5)
    end

    it "clears error_message from a previous failed run" do
      run = create(:collector_run, :running, error_message: "previous failure")
      run.mark_completed!(count: 3)

      expect(run.error_message).to be_nil
    end
  end

  describe "#mark_failed!" do
    it "transitions to failed with error message" do
      run = create(:collector_run, :running)
      run.mark_failed!(error: "timeout")

      expect(run.status).to eq("failed")
      expect(run.error_message).to eq("timeout")
      expect(run.completed_at).to be_present
    end
  end

  describe "#mark_skipped!" do
    it "transitions to skipped with reason" do
      run = create(:collector_run, :running)
      run.mark_skipped!(reason: "maat binary not found")

      expect(run.status).to eq("skipped")
      expect(run.error_message).to eq("maat binary not found")
      expect(run.completed_at).to be_present
      expect(run.artifacts_count).to eq(0)
    end

    it "persists a preserved artifact count when provided" do
      run = create(:collector_run, :running)
      run.mark_skipped!(reason: "routes require database access during Rails boot", artifacts_count: 3)

      expect(run.status).to eq("skipped")
      expect(run.artifacts_count).to eq(3)
    end
  end

  describe "collector container leases" do
    # @spec KNOWLEDGE-019
    it "refuses concurrent acquisition and lets a replacement acquire only after expiry" do
      run = create(:collector_run)
      token = run.acquire_container_lease!(host: "local", now: Time.zone.parse("2026-12-25 12:00:00 UTC"))

      expect {
        run.acquire_container_lease!(host: "local", now: Time.zone.parse("2026-12-25 12:05:00 UTC"))
      }.to raise_error(CollectorRun::ContainerLeaseUnavailable)

      replacement = run.acquire_container_lease!(host: "local", now: Time.zone.parse("2026-12-25 12:11:00 UTC"))

      expect(replacement).not_to eq(token)
      expect(run.reload.container_lease_expires_at).to eq(Time.zone.parse("2026-12-25 12:21:00 UTC"))
      expect(run.collector_container_leases).to contain_exactly(have_attributes(token: token, host: "local"))
    end

    # @spec KNOWLEDGE-019
    it "resolves current and preserved leases to the same token and expiry shape" do
      run = create(:collector_run)
      old_token = run.acquire_container_lease!(host: "local", now: 11.minutes.ago)
      current_token = run.acquire_container_lease!(host: "local")

      expect(run.container_lease_for(token: current_token, host: "local"))
        .to have_attributes(token: current_token, expires_at: run.container_lease_expires_at)
      expect(run.container_lease_for(token: old_token, host: "local"))
        .to have_attributes(token: old_token, expires_at: be < Time.current)
      expect(run.container_lease_for(token: current_token, host: "remote")).to be_nil
    end
  end

  describe "#mark_failed_unless_started!" do
    # @spec KNOWLEDGE-019
    it "fails a run its collector never started" do
      run = create(:collector_run)
      run.mark_failed_unless_started!(error: "Failed to provision collector container")

      expect(run.reload).to have_attributes(status: "failed", error_message: "Failed to provision collector container")
    end

    # @spec KNOWLEDGE-019
    it "leaves a run its collector already started untouched" do
      run = create(:collector_run, :running)
      run.mark_failed_unless_started!(error: "Failed to provision collector container")

      expect(run.reload).to have_attributes(status: "running", error_message: nil)
    end
  end
end
