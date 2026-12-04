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
    it "retains a failed delivery while permitting a later refresh" do
      first = described_class.perform_later
      failed = GoodJob::Job.find(first.job_id)
      failed.update!(finished_at: Time.current, error: "StandardError: failed sweep")
      second = described_class.perform_later

      expect(failed.reload.error).to eq("StandardError: failed sweep")
      expect(pending_sweeps.pluck(:id)).to eq([ second.job_id ])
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

  context "with concurrent producers", :good_job do
    self.use_transactional_tests = false

    let(:adapter) { GoodJob::Adapter.new(execution_mode: :external) }
    let(:queue) { "main-ci-sweep-spec-#{SecureRandom.hex(8)}" }
    let(:ready) { Queue.new }
    let(:release) { Queue.new }
    let(:workers) { [] }

    around do |example|
      original_adapter = described_class.queue_adapter
      described_class.queue_adapter = adapter
      example.run
    ensure
      3.times { release << true }
      workers.each { |worker| worker.kill.join if worker.alive? }
      described_class.queue_adapter = original_adapter
      GoodJob::Job.where(job_class: described_class.name, queue_name: queue).delete_all
    end

    def enqueue_producer(job)
      worker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { job.enqueue(queue:) }
      end
      workers << worker
      worker
    end

    def enqueue_uncommitted(job)
      worker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          GoodJob::Job.transaction do
            job.enqueue(queue:)
            ready << true
            release.pop
          end
        end
      end
      workers << worker
      worker
    end

    # @spec MAIN-CI-011
    it "coalesces another producer until the first enqueue transaction commits" do
      first_worker = enqueue_uncommitted(described_class.new)
      raise "First enqueue transaction did not start" unless ready.pop(timeout: 5)
      second_worker = enqueue_producer(described_class.new)
      raise "Second producer did not finish" unless second_worker.join(10)
      release << true
      raise "First producer did not commit" unless first_worker.join(10)
      workers.each(&:value)

      expect(GoodJob::Job.where(job_class: described_class.name, queue_name: queue).count).to eq(1)
    end

    # @spec MAIN-CI-011
    it "coalesces a second producer before the first delivery is persisted" do
      first = described_class.new
      allow(adapter).to receive(:enqueue).and_wrap_original do |enqueue, job|
        if job.job_id == first.job_id
          ready << true
          release.pop
        end
        enqueue.call(job)
      end
      first_worker = enqueue_producer(first)
      raise "First producer did not reach persistence" unless ready.pop(timeout: 5)
      second_worker = enqueue_producer(described_class.new)
      raise "Second producer did not finish" unless second_worker.join(10)
      release << true
      raise "First producer did not finish" unless first_worker.join(10)
      workers.each(&:value)

      expect(GoodJob::Job.where(job_class: described_class.name, queue_name: queue).count).to eq(1)
    end

    # @spec MAIN-CI-011
    it "persists only one pending delivery across simultaneous enqueue requests" do
      workers.concat(3.times.map do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ready << true
            release.pop
            described_class.set(queue:).perform_later
          end
        end
      end)
      3.times { raise "Enqueue producer did not start" unless ready.pop(timeout: 5) }
      3.times { release << true }
      workers.each { |worker| raise "Enqueue producer did not finish" unless worker.join(10) }
      workers.each(&:value)

      expect(GoodJob::Job.where(job_class: described_class.name, queue_name: queue).count).to eq(1)
    end
  end
end
