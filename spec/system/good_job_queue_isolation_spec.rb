# frozen_string_literal: true

require "rails_helper"
require "timeout"

class QueueIsolationProbeJob < ActiveJob::Base
  class_attribute :events, :release

  def perform(event, hold: false)
    events << event
    release.pop if hold
  end
end

class QueueIsolationControlJob < QueueIsolationProbeJob
  queue_as :within_1_hour
end

class QueueIsolationCompletionJob < QueueIsolationProbeJob
  queue_as :within_5_minutes
end

class QueueIsolationInteractiveJob < QueueIsolationProbeJob
  queue_as :within_5_seconds
end

class QueueIsolationDefaultJob < QueueIsolationProbeJob
  queue_as :default
end

class QueueIsolationMaintenanceJob < QueueIsolationProbeJob
  queue_as :maintenance
end

class QueueIsolationShadowJob < QueueIsolationProbeJob
  queue_as :shadow_evaluation
end

RSpec.describe "GoodJob queue isolation" do
  self.use_transactional_tests = false

  # @spec RAILS-CONTROL-PLANE-046
  it "reproduces head-of-line blocking in one native GoodJob pool" do
    events = Queue.new
    release = Queue.new
    probe_jobs(events:, release:)
    capsule = capsule_for("default:1", max_threads: 1)

    control = QueueIsolationDefaultJob.perform_later("control", hold: true)
    capsule.start
    expect(next_event(events)).to eq("control")

    completion = QueueIsolationDefaultJob.perform_later("completion")
    expect(GoodJob::Job.find(completion.job_id)).to have_attributes(performed_at: nil, finished_at: nil)
  ensure
    release << true if release && control
    capsule&.shutdown(timeout: -1)
    remove_jobs(control, completion) if control
    reset_probe_jobs
  end

  # @spec RAILS-CONTROL-PLANE-046 RAILS-CONTROL-PLANE-050
  it "runs completion and interactive work while an hourly control job is active" do
    events = Queue.new
    release = Queue.new
    probe_jobs(events:, release:)
    capsule = capsule_for(Paid::GoodJobConfig.queues)

    control = QueueIsolationControlJob.perform_later("control", hold: true)
    capsule.start
    expect(next_event(events)).to eq("control")

    queued = [
      QueueIsolationCompletionJob.perform_later("completion"),
      QueueIsolationInteractiveJob.perform_later("interactive"),
      QueueIsolationDefaultJob.perform_later("default"),
      QueueIsolationMaintenanceJob.perform_later("maintenance"),
      QueueIsolationShadowJob.perform_later("shadow")
    ]

    expect(queued_events(events, queued.size)).to contain_exactly("completion", "interactive", "default", "maintenance", "shadow")
  ensure
    release << true if release && control
    capsule&.shutdown(timeout: -1)
    remove_jobs(control, *queued) if control
    reset_probe_jobs
  end

  private

  def probe_jobs(events:, release:)
    jobs = [
      QueueIsolationControlJob,
      QueueIsolationCompletionJob,
      QueueIsolationInteractiveJob,
      QueueIsolationDefaultJob,
      QueueIsolationMaintenanceJob,
      QueueIsolationShadowJob
    ]
    jobs.each do |job|
      job.events = events
      job.release = release
      job.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
    end
    jobs
  end

  def capsule_for(queues, max_threads: Paid::GoodJobConfig.max_threads)
    GoodJob::Capsule.new(configuration: GoodJob::Configuration.new({
      queues:,
      max_threads:,
      execution_mode: :external,
      enable_cron: false,
      poll_interval: 1,
      shutdown_timeout: 10
    }))
  end

  def next_event(events)
    Timeout.timeout(10) { events.pop }
  end

  def queued_events(events, count)
    count.times.map { next_event(events) }
  end

  def remove_jobs(*jobs)
    ids = jobs.compact.map(&:job_id)
    GoodJob::Execution.where(active_job_id: ids).delete_all
    GoodJob::Job.where(id: ids).delete_all
  end

  def reset_probe_jobs
    probe_jobs(events: nil, release: nil).each { |job| job.queue_adapter = ActiveJob::Base.queue_adapter }
  end
end
