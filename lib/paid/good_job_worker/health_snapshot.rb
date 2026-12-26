# frozen_string_literal: true

module Paid
  module GoodJobWorker
    # Read-only GoodJob observations kept separate from the pure health policy.
    # @spec RAILS-CONTROL-PLANE-030
    class HealthSnapshot
      def initialize(pid: Process.pid, schedulers: nil)
        @pid = pid
        @schedulers = schedulers
      end

      def call
        process = GoodJob::Process.where("state ->> 'pid' = ?", @pid.to_s).order(updated_at: :desc).first
        states = process&.state&.fetch("schedulers", []) || []
        runnable = runnable_jobs
        active_executions = active_execution_counts(process)
        observed = states.map do |scheduler|
          queues = scheduler.fetch("queues")
          scheduler.merge(
            "runnable_jobs" => runnable.queue_string(queues).count,
            "active_executions" => matching_execution_count(active_executions, queues)
          )
        end

        {
          process: process && { updated_at: process.updated_at, schedulers: observed },
          schedulers_running: (@schedulers || GoodJob::Scheduler.instances).all?(&:running?),
          runnable_jobs: runnable.count
        }
      rescue ActiveRecord::ActiveRecordError
        { process: nil, runnable_jobs: 0 }
      end

      private

      def runnable_jobs
        GoodJob::Job.unfinished.only_scheduled.exclude_paused.advisory_unlocked.where(locked_by_id: nil)
      end

      def active_execution_counts(process)
        return {} unless process

        GoodJob::Execution.where(process_id: process.id, finished_at: nil).joins(:job).group("good_jobs.queue_name").count
      end

      def matching_execution_count(counts, queues)
        parsed = GoodJob::Job.queue_parser(queues)
        return counts.values.sum if parsed[:all]

        if parsed[:exclude]
          counts.reject { |queue, _count| parsed[:exclude].include?(queue) }.values.sum
        else
          parsed.fetch(:include, []).sum { |queue| counts.fetch(queue, 0) }
        end
      end
    end
  end
end
