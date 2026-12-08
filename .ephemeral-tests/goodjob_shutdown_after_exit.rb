# frozen_string_literal: true

require_relative "../config/environment"
require "json"
require "open3"
require "stringio"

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
  Object.const_set("MaintenanceShutdownProbeJob", Class.new(ActiveJob::Base))
  ENV["PAID_EXECUTOR_REPLAY_REQUIRED"] = "false"
  code, status = Open3.capture2e({ "PYTHONPATH" => Rails.root.join("bin/lib").to_s },
    "python3", "-c", "from dev_executor_handoff import PREFLIGHT; print(PREFLIGHT)")
  raise "Preflight extraction failed" unless status.success?

  previous = $stdout
  captured = StringIO.new
  begin
    $stdout = captured
    eval(code, TOPLEVEL_BINDING, "native_executor_preflight") # rubocop:disable Security/Eval
  ensure
    $stdout = previous
  end
  line = captured.string.lines.find { |value| value.start_with?("executor_preflight:") }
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
