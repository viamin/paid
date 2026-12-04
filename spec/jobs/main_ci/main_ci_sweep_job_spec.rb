# frozen_string_literal: true

require "rails_helper"

RSpec.describe MainCiSweepJob do
  include ActiveJob::TestHelper

  # @spec MAIN-CI-001 MAIN-CI-007
  it "polls only active opted-in projects through the existing queue" do
    enabled = create(:project, review_settings: { "main_ci_recovery" => { "enabled" => true,
      "required_workflows" => [ ".github/workflows/ci.yml" ], "executor_revision" => "e" * 40 } })
    create(:project)
    expect { described_class.perform_now }.to have_enqueued_job(MainCiReconciliationJob).with(enabled.id).exactly(:once)
  end

  describe "pending sweep deliveries", :good_job do
    around do |example|
      original_adapter = described_class.queue_adapter
      described_class.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
      example.run
    ensure
      described_class.queue_adapter = original_adapter
    end

    def pending_sweeps
      GoodJob::Job.where(job_class: described_class.name, finished_at: nil)
    end

    # @spec MAIN-CI-011
    it "coalesces repeated requests into one pending delivery" do
      first = described_class.perform_later
      3.times { described_class.perform_later }

      expect(pending_sweeps.pluck(:id)).to eq([ first.job_id ])
    end

    # @spec MAIN-CI-011
    it "permits another refresh after the preceding delivery finishes" do
      first = described_class.perform_later
      GoodJob::Job.find(first.job_id).perform(lock_id: SecureRandom.uuid)
      second = described_class.perform_later

      expect(GoodJob::Job.find(first.job_id).finished_at).to be_present
      expect(pending_sweeps.pluck(:id)).to eq([ second.job_id ])
    end

    # @spec MAIN-CI-011
    it "retains one trailing refresh while the first sweep is running" do
      enabled = create(:project, review_settings: { "main_ci_recovery" => { "enabled" => true,
        "required_workflows" => [ ".github/workflows/ci.yml" ], "executor_revision" => "e" * 40 } })
      allow(MainCiReconciliationJob).to receive(:perform_later).with(enabled.id) do
        3.times { described_class.perform_later }
      end
      first = described_class.perform_later

      GoodJob::Job.find(first.job_id).perform(lock_id: SecureRandom.uuid)

      expect(GoodJob::Job.find(first.job_id).finished_at).to be_present
      expect(pending_sweeps.count).to eq(1)
      expect(pending_sweeps.first.id).not_to eq(first.job_id)
    end

    # @spec MAIN-CI-011
    it "allows a fresh request after an enqueue transaction rolls back" do
      GoodJob::Job.transaction(requires_new: true) do
        described_class.perform_later
        raise ActiveRecord::Rollback
      end
      first = described_class.perform_later
      described_class.perform_later

      expect(pending_sweeps.pluck(:id)).to eq([ first.job_id ])
    end
  end
end
