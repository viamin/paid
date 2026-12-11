# frozen_string_literal: true

# Diagnostic-only formatter; never merge this worktree.
class HeartbeatExampleTrace
  RSpec::Core::Formatters.register self, :example_started, :example_finished

  def initialize(output)
    @output = output
    @output.sync = true
  end

  def example_started(notification)
    @output.puts("START #{notification.example.id} #{notification.example.full_description}")
  end

  def example_finished(notification)
    @output.puts("FINISH #{notification.example.id}")
  end
end
