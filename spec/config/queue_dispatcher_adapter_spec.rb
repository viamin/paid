# frozen_string_literal: true

require "rails_helper"

# @spec TEST-SUITE-064
RSpec.describe QueueDispatcherAdapter do
  around do |example|
    shared_adapter = ActiveJob::Base.queue_adapter
    example.run
  ensure
    ActiveJob::Base.queue_adapter = shared_adapter
  end

  it "realigns the dispatcher with the shared adapter after a group hook restores it" do
    shared_adapter = ActiveJob::Base.queue_adapter
    temporary_adapter = ActiveJob::QueueAdapters::TestAdapter.new

    # A group hook swaps the shared adapter, the suite pins the dispatcher to
    # it, and the group hook then restores the shared adapter after the suite's
    # per-example cleanup ran.
    ActiveJob::Base.queue_adapter = temporary_adapter
    ProcessRunQueueJob.queue_adapter = temporary_adapter
    ActiveJob::Base.queue_adapter = shared_adapter

    described_class.align!

    expect(ProcessRunQueueJob.queue_adapter).to be(ActiveJob::Base.queue_adapter)
  end

  it "keeps the dispatcher on the shared adapter" do
    expect(ProcessRunQueueJob.queue_adapter).to be(ActiveJob::Base.queue_adapter)
  end
end
