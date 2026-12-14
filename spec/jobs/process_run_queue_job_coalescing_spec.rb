# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProcessRunQueueJob, :good_job do
  self.use_transactional_tests = false

  around do |example|
    original_adapter = ActiveJob::Base.queue_adapter
    GoodJob::Job.where(job_class: described_class.name).delete_all
    ActiveJob::Base.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    example.run
  ensure
    ActiveJob::Base.queue_adapter = original_adapter
    GoodJob::Job.where(job_class: described_class.name).delete_all
  end

  def performing_delivery
    job = described_class.perform_later
    GoodJob::Job.find(job.provider_job_id).tap do |record|
      record.update!(performed_at: Time.current, locked_by_id: SecureRandom.uuid)
    end
  end

  def with_dispatcher_mutex
    connection = ActiveRecord::Base.connection
    holder = PG.connect(connection.raw_connection.conninfo_hash.compact_blank)
    acquired = holder.exec("SELECT pg_try_advisory_lock(#{described_class::ADVISORY_LOCK_KEY})").getvalue(0, 0)
    raise "Dispatcher mutex fixture could not acquire its lock" unless acquired == "t"

    expect(connection.select_value("SELECT pg_try_advisory_lock(#{described_class::ADVISORY_LOCK_KEY})")).to be(false)
    yield
  ensure
    holder&.close
  end

  # @spec RAILS-CONTROL-PLANE-053
  it "completes a colliding native delivery without admission or concurrency retry" do
    performing_delivery
    collision = described_class.perform_later
    expect(collision).to be_present
    expect(ExecutionAdmission::ReconcileRequests).not_to receive(:call)

    result = nil
    with_dispatcher_mutex do
      result = GoodJob::Job.find(collision.provider_job_id).perform(lock_id: SecureRandom.uuid)
    end

    expect(result.handled_error).to be_nil
    expect(result.unhandled_error).to be_nil
    expect(result.retried?).to be(false)
    expect(GoodJob::Job.where(active_job_id: collision.job_id, finished_at: nil)).not_to exist
  end

  # @spec RAILS-CONTROL-PLANE-053
  it "keeps one pending wakeup while a dispatcher is performing without moving its schedule" do
    freeze_time do
      performing_delivery
      follow_up = described_class.set(wait: 10.seconds).perform_later
      deadline = GoodJob::Job.find(follow_up.provider_job_id).scheduled_at
      described_class.perform_later
      described_class.perform_later

      pending = GoodJob::Job.where(job_class: described_class.name, performed_at: nil, finished_at: nil)
      expect(pending.count).to eq(1)
      expect(pending.sole.active_job_id).to eq(follow_up.job_id)
      expect(pending.sole.scheduled_at).to eq(deadline)
    end
  end
end
