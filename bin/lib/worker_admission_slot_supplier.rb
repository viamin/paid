# frozen_string_literal: true

require "thread"
require "temporalio/worker/thread_pool"
require "temporalio/worker/tuner"
require "temporalio/worker/poller_behavior"
require_relative "../../lib/paid/worker_admission"
require_relative "../../lib/paid/worker_admission/slot_pool"

module Paid
  module WorkerAdmission
    RESERVATION_POLL_INTERVAL = 0.05
    WORKFLOW_POLLER_OPTIONS = {
      max_cached_workflows: 1000,
      nonsticky_to_sticky_poll_ratio: 0.2
    }.freeze

    # SDK defaults may auto-enroll pollers in server-controlled autoscaling.
    # Admission accounts for a fixed number of outstanding polls.
    # @spec TEMPORAL-ORCHESTRATION-024
    def self.poller_options(workflow_task_polls:, activity_task_polls:)
      {
        workflow_task_poller_behavior: Temporalio::Worker::PollerBehavior::SimpleMaximum.new(workflow_task_polls),
        activity_task_poller_behavior: Temporalio::Worker::PollerBehavior::SimpleMaximum.new(activity_task_polls)
      }
    end

    def self.slot_pools(directory:, role:, profile:)
      nonsticky = [ (Integer(profile.fetch("workflow_task_polls")) * WORKFLOW_POLLER_OPTIONS.fetch(:nonsticky_to_sticky_poll_ratio)).floor, 1 ].max
      specifications = {
        "workflow" => profile.fetch("workflow_slots"), "activity" => profile.fetch("activity_slots"),
        "local" => profile.fetch("local_activity_slots"),
        "workflow-nonsticky-poll" => nonsticky,
        "workflow-sticky-poll" => [ Integer(profile.fetch("workflow_task_polls")) - nonsticky, 1 ].max,
        "activity-poll" => profile.fetch("activity_task_polls")
      }
      specifications.to_h do |type, count|
        [ type, SlotPool.new(directory:, name: "#{role}-#{type}", capacity: count) ]
      end
    end

    def self.slot_pool_identity(directory:, profiles:)
      identities = profiles.to_h do |role, profile|
        [ role, slot_pools(directory:, role:, profile:).transform_values(&:identity) ]
      end
      { "protocol" => 2, "directory" => File.realpath(directory), "identities" => identities }
    end

    # Keep the SDK dependency on the worker boot path, outside Rails autoload.
    # @spec TEMPORAL-ORCHESTRATION-021
    def self.tuner(workflow_slots:, activity_slots:, local_activity_slots:,
      workflow_task_polls:, activity_task_polls:, readiness_file:, pool_directory: nil, role: nil)
      workflow_polls = Integer(workflow_task_polls)
      activity_polls = Integer(activity_task_polls)
      raise ArgumentError, "poll counts must be positive" unless workflow_polls.positive? && activity_polls.positive?

      nonsticky = [ (workflow_polls * WORKFLOW_POLLER_OPTIONS.fetch(:nonsticky_to_sticky_poll_ratio)).floor, 1 ].max
      workflow_poll_slots = { false => nonsticky, true => [ workflow_polls - nonsticky, 1 ].max }
      pools = pool_directory ? slot_pools(directory: pool_directory, role:, profile: {
        "workflow_slots" => workflow_slots, "activity_slots" => activity_slots, "local_activity_slots" => local_activity_slots,
        "workflow_task_polls" => workflow_polls, "activity_task_polls" => activity_polls
      }) : {}
      workflow_poll_pools = pool_directory ? { false => pools.fetch("workflow-nonsticky-poll"), true => pools.fetch("workflow-sticky-poll") } : {}
      activity_poll_pools = pool_directory ? { false => pools.fetch("activity-poll") } : {}
      Temporalio::Worker::Tuner.new(
        workflow_slot_supplier: SlotSupplier.new(slots: workflow_slots, poll_slots: workflow_poll_slots, readiness_file:, pool: pools["workflow"], poll_pools: workflow_poll_pools),
        activity_slot_supplier: SlotSupplier.new(slots: activity_slots, poll_slots: { false => activity_polls }, readiness_file:, pool: pools["activity"], poll_pools: activity_poll_pools),
        local_activity_slot_supplier: pools["local"] ? SlotSupplier.new(slots: local_activity_slots, readiness_file:, pool: pools["local"], gate: false) :
          Temporalio::Worker::Tuner::SlotSupplier::Fixed.new(local_activity_slots)
      )
    end

    # A permit owns its shared lock before polling and until SDK release.
    # A separate request must stop reader renewal before an updater can drain.
    # @spec TEMPORAL-ORCHESTRATION-021
    class SlotSupplier < Temporalio::Worker::Tuner::SlotSupplier::Custom
      Permit = Struct.new(:lock, :poll_key, :pool_lease, :poll_lease)

      def initialize(slots:, readiness_file:, poll_slots: { false => 1, true => 1 }, pool: nil, gate: true, poll_pools: {})
        @pool = pool
        @poll_pools = poll_pools
        @gate = gate
        @available_slots = Integer(slots)
        raise ArgumentError, "slots must be positive" unless @available_slots.positive?

        @available_polls = poll_slots.transform_values do |count|
          value = Integer(count)
          raise ArgumentError, "poll capacity must be positive" unless value.positive?

          value
        end
        @gate_identity = WorkerAdmission.gate_identity(readiness_file)
        @lock_path = WorkerAdmission.lock_path(readiness_file)
        @request_path = WorkerAdmission.request_path(readiness_file)
        @mutex = Mutex.new
        @available = ConditionVariable.new
      end

      def reserve_slot(context, cancellation)
        poll_key = context.respond_to?(:sticky?) && context.sticky? == true
        until cancellation.canceled?
          permit = acquire_permit(poll_key)
          if permit
            if cancellation.canceled?
              release_permit(permit)
              return
            end

            return yield(permit)
          end

          @mutex.synchronize { @available.wait(@mutex, RESERVATION_POLL_INTERVAL) }
        end
      end

      def try_reserve_slot(_context)
        acquire_permit(nil)
      end

      def mark_slot_used(context)
        @mutex.synchronize do
          return_poll_capacity(context.permit)
          @available.broadcast
        end
        nil
      end

      def release_slot(context)
        release_permit(context.permit)
      end

      private

      def acquire_permit(poll_key)
        return if draining?
        return unless claim_slot(poll_key)

        transferred = false
        begin
          if @gate
            lock = File.open(@lock_path, File::RDWR | File::NOFOLLOW, 0o600)
            unless lock.stat.dev == @gate_identity.fetch("device") && lock.stat.ino == @gate_identity.fetch("inode")
              raise SlotPool::IdentityError, "admission gate identity changed"
            end
            return unless lock.flock(File::LOCK_SH | File::LOCK_NB)
            return if draining?
          end

          poll_pool = @poll_pools[poll_key] unless poll_key.nil?
          poll_lease = poll_pool&.acquire
          return if poll_pool && !poll_lease

          pool_lease = @pool&.acquire
          return if @pool && !pool_lease

          transferred = true
          Permit.new(lock, poll_key, pool_lease, poll_lease)
        ensure
          unless transferred
            lock&.close
            pool_lease&.close
            poll_lease&.close
            return_failed_claim(poll_key)
          end
        end
      rescue SystemCallError, SlotPool::IdentityError => error
        report = @mutex.synchronize do
          next false if @admission_error_logged

          @admission_error_logged = true
        end
        warn JSON.generate(event: "temporal.worker_admission_closed", error_class: error.class.name) if report
        nil
      end

      def draining?
        return false unless @gate

        File.lstat(@request_path)
        true
      rescue Errno::ENOENT
        false
      rescue SystemCallError
        true
      end

      def claim_slot(poll_key)
        @mutex.synchronize do
          return false if @available_slots.zero?
          return false if !poll_key.nil? && @available_polls.fetch(poll_key, 0).zero?

          @available_slots -= 1
          @available_polls[poll_key] -= 1 unless poll_key.nil?
          true
        end
      end

      def return_failed_claim(poll_key)
        @mutex.synchronize do
          @available_slots += 1
          @available_polls[poll_key] += 1 unless poll_key.nil?
          @available.broadcast
        end
      end

      def release_permit(permit)
        permit.pool_lease&.close
        permit.lock&.close
        @mutex.synchronize do
          @available_slots += 1
          return_poll_capacity(permit)
          @available.broadcast
        end
      end

      def return_poll_capacity(permit)
        return if permit.poll_key.nil?

        permit.poll_lease&.close
        permit.poll_lease = nil
        @available_polls[permit.poll_key] += 1
        permit.poll_key = nil
      end
    end
  end
end
