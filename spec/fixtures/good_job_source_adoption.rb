# frozen_string_literal: true

# @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
class GoodJobSourceAdoptionFixture
  class Probe < ActiveJob::Base
    class_attribute :started, :release
    def perform(hold)
      started << job_id
      release.pop if hold
    end
  end

  attr_reader :started, :release, :owner, :successor, :first, :second, :queued_before, :adoption

  def initialize(workspace:, receipt:)
    @started = Queue.new
    @release = Queue.new
    Probe.started = started
    Probe.release = release
    Probe.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    queue = "source-adoption-#{SecureRandom.hex(8)}"
    configuration = GoodJob::Configuration.new({ queues: "#{queue}:1", max_threads: 1,
      execution_mode: :external, enable_cron: "false", poll_interval: 1 })
    @owner = GoodJob::Capsule.new(configuration:)
    @successor = GoodJob::Capsule.new(configuration:)
    @first = Probe.set(queue:).perform_later(true)
    @second = Probe.set(queue:).perform_later(false)
    @queued_before = queued_attributes
    @adoption = Paid::GoodJobWorker::SourceAdoption.new(workspace:, source: "primary", capsule: owner,
      current: receipt, preflight: ->(_target) { receipt }, replace: ->(*) { successor.start })
    owner.start
  end

  def queued_attributes
    GoodJob::Job.find(second.job_id).attributes.slice("id", "serialized_params", "scheduled_at")
  end

  def wait_for_old_shutdown
    Timeout.timeout(10) { sleep 0.025 until owner.shutdown? }
  end

  def wait_for_second_completion
    Timeout.timeout(10) { sleep 0.025 until GoodJob::Job.find(second.job_id).finished_at }
  end

  def job_ids
    [ first.job_id, second.job_id ]
  end

  def close
    release << true
    owner.shutdown(timeout: -1)
    successor.shutdown(timeout: -1)
    GoodJob::Execution.where(active_job_id: job_ids).delete_all
    GoodJob::Job.where(id: job_ids).delete_all
  end
end
