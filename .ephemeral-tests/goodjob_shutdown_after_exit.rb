# frozen_string_literal: true

require_relative "../config/environment"
require "json"
require "open3"

raise "Isolated test environment required" unless Rails.env.test?
row = GoodJob::Job.find(ARGV.fetch(0))
owner = row.locked_by_id
begin
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 330
  while owner && GoodJob::Process.active.where(id: owner).exists?
    raise "Native process expiry did not settle" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

    sleep 1
  end
  GoodJob::Process.where(id: owner).cleanup if owner
  row.reload
  puts "goodjob_shutdown_ownership:" + JSON.generate({ performed: row.performed_at.present?,
    finished: row.finished_at.present?, native_running: row.running?, claim_recorded: row.locked_by_id.present? })
  code, status = Open3.capture2e({ "PYTHONPATH" => Rails.root.join("bin/lib").to_s },
    "python3", "-c", "from dev_executor_handoff import PREFLIGHT; print(PREFLIGHT)")
  raise "Preflight extraction failed" unless status.success?

  fixture = <<~RUBY
    require "rspec/mocks/standalone"
    allow(Rails.env).to receive(:development?).and_return(true)
    class MaintenanceShutdownProbeJob < ActiveJob::Base; end
  RUBY
  output, preflight_status = Open3.capture2e({ "PAID_EXECUTOR_REPLAY_REQUIRED" => "false" },
    "bin/rails", "runner", fixture + code)
  raise "Native preflight failed: #{output.lines.last(30).join}" unless preflight_status.success?

  line = output.lines.find { |value| value.start_with?("executor_preflight:") }
  raise "Preflight result missing" unless line

  data = JSON.parse(line.delete_prefix("executor_preflight:"))
  puts "goodjob_shutdown_after_exit:" + JSON.generate({
    performed: row.performed_at.present?, finished: row.finished_at.present?,
    native_running: row.running?, claim_recorded: row.locked_by_id.present?,
    executing_jobs: data.fetch("executing_jobs"), executions_count: row.executions_count
  })
ensure
  row.destroy!
end
