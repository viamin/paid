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
      duplicate = build(:collector_run, project_version: existing.project_version, collector_type: existing.collector_type)
      expect { duplicate.save!(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  describe "scopes" do
    let!(:completed_run) { create(:collector_run, :completed) }
    let!(:failed_run) { create(:collector_run, :failed) }
    let!(:pending_run) { create(:collector_run) }

    it { expect(described_class.completed).to contain_exactly(completed_run) }
    it { expect(described_class.failed).to contain_exactly(failed_run) }
    it { expect(described_class.by_status("pending")).to contain_exactly(pending_run) }

    it "returns skipped runs" do
      skipped_run = create(:collector_run, :skipped)
      expect(described_class.skipped).to contain_exactly(skipped_run)
    end
  end

  describe "status transitions" do
    it "marks a run running, sets started_at, and clears stale fields" do
      run = create(:collector_run, :failed)
      run.mark_running!
      expect(run).to have_attributes(status: "running", completed_at: nil, duration_ms: nil, artifacts_count: nil, error_message: nil)
      expect(run.started_at).to be_present
    end

    it "marks a run completed with duration and count" do
      run = create(:collector_run, :running, error_message: "previous failure")
      run.mark_completed!(count: 5)
      expect(run).to have_attributes(status: "completed", artifacts_count: 5, error_message: nil)
      expect(run.completed_at).to be_present
      expect(run.duration_ms).to be_present
    end

    it "marks a run failed" do
      run = create(:collector_run, :running)
      run.mark_failed!(error: "timeout")
      expect(run).to have_attributes(status: "failed", error_message: "timeout")
      expect(run.completed_at).to be_present
    end

    it "marks a run skipped, sets completed_at, and defaults artifacts_count to zero" do
      run = create(:collector_run, :running)
      run.mark_skipped!(reason: "maat binary not found")
      expect(run).to have_attributes(status: "skipped", error_message: "maat binary not found", artifacts_count: 0)
      expect(run.completed_at).to be_present
    end

    it "marks a run skipped and preserves a provided artifact count" do
      run = create(:collector_run, :running)
      run.mark_skipped!(reason: "routes require database access during Rails boot", artifacts_count: 3)
      expect(run).to have_attributes(status: "skipped", artifacts_count: 3)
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
  end
end
