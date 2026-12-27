# frozen_string_literal: true

require "json"
require "rspec/core/formatters"

# @spec TEST-SUITE-044
class TiaProfileEvents
  RSpec::Core::Formatters.register self, :start, :example_finished, :dump_summary, :close

  def initialize(_output)
    @events = File.open(ENV.fetch("TIA_PROFILE_EVENTS"), "a")
    @events.sync = true
  end

  def start(notification)
    emit("start", expected_examples: notification.count)
  end

  def example_finished(notification)
    example = notification.example
    emit("example", id: example.id, status: example.execution_result.status,
      file: example.metadata[:file_path])
  end

  def dump_summary(notification)
    emit("summary", duration: notification.duration,
      examples: notification.example_count, failures: notification.failure_count,
      pending: notification.pending_count,
      outside_errors: notification.errors_outside_of_examples_count)
  end

  def close(_notification)
    emit("close")
    @events.close
  end

  private

  def emit(event, **data)
    @events.puts(JSON.generate(data.merge(event: event,
      monotonic: Process.clock_gettime(Process::CLOCK_MONOTONIC))))
  end
end
