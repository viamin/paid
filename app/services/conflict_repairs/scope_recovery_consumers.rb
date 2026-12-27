# frozen_string_literal: true

module ConflictRepairs
  # @spec AUTO-MERGE-015
  class ScopeRecoveryConsumers
    CAPABILITY_KEY = "paid_scope_recovery_consumer"
    PROTOCOL = 4
    CAPABILITY = {
      "protocol" => PROTOCOL,
      "timeout_artifacts" => true,
      "replacement_ranges" => true,
      "bounded_attempts" => true,
      "typed_failures" => true,
      "shared_deadline" => true
    }.freeze
    # GoodJob renews process heartbeats on a 30-second task that a busy worker
    # can delay for minutes; a tighter bound silently disabled scope recovery
    # on loaded hosts. Freshness follows GoodJob's own liveness window.
    MAX_AGE = GoodJob::Process::EXPIRED_INTERVAL

    def self.capability
      components = [ ReassessConflictRepairScopeJob, ReassessAutomaticConflictScopeJob,
        AutomaticScopeReassessment, ReassessScope, AssessScope ]
      return unless components.all? do |component|
        component.const_defined?(:SCOPE_RECOVERY_PROTOCOL, false) &&
          component.const_get(:SCOPE_RECOVERY_PROTOCOL, false) == PROTOCOL
      end
      return unless Llm::Request.const_defined?(:DEADLINE_PROTOCOL, false) && Llm::Request::DEADLINE_PROTOCOL == 1

      CAPABILITY
    rescue NameError
      nil
    end

    def self.ready?(now: Time.current)
      processes = GoodJob::Process.active.to_a
      return false if processes.empty?
      return false unless processes.all? do |process|
        process.state.is_a?(Hash) && process.updated_at&.between?(now - MAX_AGE, now + 5.seconds) &&
          process.state[CAPABILITY_KEY] == CAPABILITY
      end

      queue = ReassessAutomaticConflictScopeJob.queue_name
      processes.any? do |process|
        schedulers = process.state["schedulers"]
        schedulers.is_a?(Array) && schedulers.any? { |scheduler| polls_queue?(scheduler, queue) }
      end
    end

    def self.polls_queue?(scheduler, queue)
      return false unless scheduler.is_a?(Hash) && scheduler["max_threads"].is_a?(Integer) &&
        scheduler["max_threads"].positive? && scheduler["queues"].is_a?(String)

      parsed = GoodJob::Job.queue_parser(scheduler.fetch("queues"))
      parsed[:all] || parsed[:include]&.include?(queue) || (parsed[:exclude] && !parsed[:exclude].include?(queue))
    end
    private_class_method :polls_queue?
  end
end
