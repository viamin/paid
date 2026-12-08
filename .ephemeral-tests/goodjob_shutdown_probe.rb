# frozen_string_literal: true

require_relative "../config/environment"
require "timeout"
require "json"

raise "Isolated test environment required" unless Rails.env.test?
raise "Pinned GoodJob required" unless GoodJob::VERSION == "4.24.1"
duration = Integer(ARGV.fetch(0))
raise "Unsupported probe duration" unless [ 0, 300 ].include?(duration)
started = Queue.new
probe = Class.new(ActiveJob::Base)
Object.const_set("MaintenanceShutdownProbeJob", probe)
probe.queue_adapter = GoodJob::Adapter.new(execution_mode: :external)
queue = "maintenance-shutdown-probe-#{Process.pid}"
probe.queue_as(queue)
probe.define_method(:perform) do
  started << job_id
  sleep duration
end
capsule = GoodJob::Capsule.new(configuration: GoodJob::Configuration.new({
  execution_mode: :external, queues: queue, max_threads: 1,
  enable_cron: false, poll_interval: 0.1
}))
job = nil
begin
  job = probe.perform_later
  capsule.start
  observed = Timeout.timeout(15) { started.pop }
  raise "Unexpected job started" unless observed == job.job_id
  before = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  capsule.shutdown(timeout: 25)
  row = GoodJob::Job.find_by(id: job.job_id)
  result = { job_id: job.job_id, duration: duration, shutdown_seconds: Process.clock_gettime(Process::CLOCK_MONOTONIC) - before,
    shutdown_complete: capsule.shutdown?, persisted: row.present?,
    performed: row&.performed_at.present?, finished: row&.finished_at.present?,
    native_running: row&.running? || false, claim_recorded: row&.locked_by_id.present?,
    executions_count: row&.executions_count }
  puts "goodjob_shutdown_probe:" + JSON.generate(result)
ensure
  capsule.shutdown(timeout: 0)
  GoodJob::Job.where(id: job.job_id).destroy_all if job && duration.zero?
end
