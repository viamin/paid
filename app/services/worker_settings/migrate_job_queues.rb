# frozen_string_literal: true

module WorkerSettings
  # Run after draining old workers and before retiring their queue allocation.
  class MigrateJobQueues
    MAX_DELIVERIES = 500

    # @spec RAILS-CONTROL-PLANE-047
    def self.call
      migrated = 0
      pending.limit(MAX_DELIVERIES).find_each(batch_size: 100) do |job|
        migrated += 1 if migrate(job)
      end
      { migrated: migrated, remaining: legacy.unfinished.count }
    end

    def self.legacy = GoodJob::Job.where(queue_name: GoodJobQueues::LEGACY.keys)

    def self.pending
      legacy.where(finished_at: nil, performed_at: nil, locked_at: nil, locked_by_id: nil)
    end

    def self.migrate(job)
      acquired = job.advisory_lock
      return false unless acquired

      job.with_lock do
        return false unless pending.where(id: job.id).exists?
        return false unless job.serialized_params.is_a?(Hash)

        name = job.serialized_params["job_class"]
        return false unless name == job.job_class

        klass = name.safe_constantize
        return false unless klass.is_a?(Class) && klass < ApplicationJob

        queue = klass.new.queue_name
        return false unless GoodJobQueues::TARGETS.key?(queue)

        job.update_columns(queue_name: queue, serialized_params: job.serialized_params.merge("queue_name" => queue))
        true
      end
    ensure
      job.advisory_unlock if acquired
    end

    private_class_method :legacy, :pending, :migrate
  end
end
