# frozen_string_literal: true

# Keeps the shared queue dispatcher on the adapter the suite reads.
#
# A job class caches the adapter it was handed, so the dispatcher can end up
# pinned to an adapter that is no longer the shared one. A group hook that
# swaps the shared adapter and restores it after the suite's per-example
# cleanup ran leaves exactly that state behind: the dispatcher delivers to a
# queue no spec reads, and the enqueued-job expectations report zero
# deliveries even though the job was enqueued.
#
# @spec TEST-SUITE-064
module QueueDispatcherAdapter
  module_function

  # Point the shared dispatcher at the shared adapter.
  def align!
    ProcessRunQueueJob.queue_adapter = ActiveJob::Base.queue_adapter
  end
end
