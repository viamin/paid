# frozen_string_literal: true

# Never-merge fault injection: an inherited per-job adapter must not own this fixture's queue.
require_relative '../spec/rails_helper'
require 'active_job/test_helper'
RSpec.configure do |config|
  config.around(:each, file_path: /queue_agent_run_activity_concurrency_spec\.rb\z/) do |example|
    original = ProcessRunQueueJob._test_adapter
    shadow = ActiveJob::QueueAdapters::TestAdapter.new
    ProcessRunQueueJob.enable_test_adapter(shadow)
    begin
      example.run
      raise 'Fixture leaked its dispatcher test adapter' unless ProcessRunQueueJob._test_adapter.equal?(shadow)
    ensure
      ProcessRunQueueJob.enable_test_adapter(original)
    end
  end
end
