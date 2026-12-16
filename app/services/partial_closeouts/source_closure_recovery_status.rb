# frozen_string_literal: true

module PartialCloseouts
  # Public, bounded recovery state shared by run detail, request admission, and MCP.
  # @spec PARTIAL-CLOSEOUT-072
  class SourceClosureRecoveryStatus
    Status = Data.define(:state, :automatic_retry, :automatic_attempts, :automatic_remaining,
      :operator_attempts, :operator_remaining, :stop_reason, :failure_category, :action, :guidance) do
      def blocked? = state.in?(%w[blocked branch_mismatch waiting])
      def request_operator_recovery? = action == "request_operator_recovery"
    end

    def self.for(...) = new(...).status

    def initialize(agent_run:, actor: nil)
      @agent_run = agent_run
      @actor = actor
    end

    def status
      Status.new(state:, automatic_retry: state == "scheduled", automatic_attempts:, automatic_remaining:,
        operator_attempts:, operator_remaining:, stop_reason: recovery["stop_reason"],
        failure_category: recovery["failure_category"], action:, guidance:)
    end

    private

    attr_reader :agent_run, :actor

    def recovery = agent_run.reconciliation.to_h.fetch(SourceClosureRecovery::KEY, {})
    def automatic_attempts = recovery.fetch("automatic_recovery_attempt", recovery.fetch("recovery_attempt", 0)).to_i
    def operator_attempts = recovery.fetch("operator_recovery_attempt", 0).to_i
    def automatic_remaining = [ SourceClosureRecovery::MAX_AUTOMATIC_RECOVERY_ATTEMPTS - automatic_attempts, 0 ].max
    def operator_remaining = [ SourceClosureRecovery::MAX_OPERATOR_RECOVERY_ATTEMPTS - operator_attempts, 0 ].max

    def state
      return "completed" unless agent_run.waiting_recovery?
      return "branch_mismatch" if recovery["failure_category"] == "branch_mismatch"
      return "claimed" if recovery["claimed_at"].present?
      return "blocked" if recovery["stop_reason"].present?
      return "scheduled" if recovery["next_retry_at"].present?

      "waiting"
    end

    def action
      return "none" if state == "completed"
      return "wait" if state.in?(%w[scheduled claimed])
      return "none" unless operator_recovery_available?

      "request_operator_recovery"
    end

    def operator_recovery_available?
      return false if operator_remaining.zero? || actor.nil?

      SourceClosureRecoveryAdmission.call(agent_run:, operator: actor, operator_claim: true).allowed
    end

    def guidance
      return "Recovery completed authoritatively from the run lifecycle." if state == "completed"
      return "Automatic recovery is scheduled; wait for the scheduled assessment attempt." if state == "scheduled"
      return "A recovery assessment is actively claimed; wait for the owner to finish or release it." if state == "claimed"
      return "The operator recovery allowance is exhausted. Preserved work remains on the original run." if operator_remaining.zero?
      return "Branch and head no longer match. Preserved work remains on the original run; an authorized operator may request an assessment retry." if state == "branch_mismatch"
      return "No automatic retry is scheduled. Preserved work remains on the original run; an authorized operator may request an assessment retry." if state == "waiting"

      "#{recovery.fetch("stop_reason").humanize}. Preserved work remains on the original run; an authorized operator may request an assessment retry."
    end
  end
end
