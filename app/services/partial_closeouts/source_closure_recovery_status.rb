# frozen_string_literal: true

module PartialCloseouts
  # Public, bounded recovery state shared by run detail, request admission, and MCP.
  # @spec PARTIAL-CLOSEOUT-072
  class SourceClosureRecoveryStatus
    Status = Data.define(:state, :automatic_retry, :automatic_attempts, :automatic_remaining,
      :operator_attempts, :operator_remaining, :stop_reason, :failure_category, :admission_reason,
      :action, :guidance) do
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
        failure_category: recovery["failure_category"], admission_reason:, action:, guidance:)
    end

    private

    attr_reader :agent_run, :actor

    def recovery = agent_run.reconciliation.to_h.fetch(SourceClosureRecovery::KEY, {})
    def automatic_attempts = recovery.fetch("automatic_recovery_attempt", recovery.fetch("recovery_attempt", 0)).to_i
    def operator_attempts = recovery.fetch("operator_recovery_attempt", 0).to_i
    def automatic_remaining = [ SourceClosureRecovery::MAX_AUTOMATIC_RECOVERY_ATTEMPTS - automatic_attempts, 0 ].max
    def operator_remaining = [ SourceClosureRecovery::MAX_OPERATOR_RECOVERY_ATTEMPTS - operator_attempts, 0 ].max

    def state
      return "completed" if agent_run.successful?
      return "inactive" unless agent_run.waiting_recovery?
      return "claimed" if SourceClosureRecovery.claim_active?(agent_run:)
      return "scheduled" if recovery["next_retry_at"].present?
      return "branch_mismatch" if recovery["failure_category"] == "branch_mismatch"
      return "blocked" if recovery["stop_reason"].present?

      "waiting"
    end

    def action
      return "none" if state.in?(%w[completed inactive])
      return "wait" if state.in?(%w[scheduled claimed])
      return "none" unless operator_recovery_available?

      "request_operator_recovery"
    end

    def operator_recovery_available?
      return false if operator_remaining.zero? || actor.nil?

      admission.allowed
    end

    def admission
      @admission ||= SourceClosureRecovery.operator_admission(agent_run:, operator: actor)
    end

    def admission_reason
      return unless state.in?(%w[blocked branch_mismatch waiting])

      admission.reason if actor && operator_remaining.positive? && !admission.allowed
    end

    def guidance
      return "Recovery completed authoritatively from the run lifecycle." if state == "completed"
      return "Recovery is inactive because the run is #{agent_run.status.humanize.downcase}. Preserved work remains on the original run; no recovery action is available." if state == "inactive"
      return "Automatic recovery is scheduled; wait for the scheduled assessment attempt." if state == "scheduled"
      return "A recovery assessment is actively claimed; wait for the owner to finish or release it." if state == "claimed"
      return "The operator recovery allowance is exhausted. Preserved work remains on the original run." if operator_remaining.zero?
      return denial_guidance if admission_reason
      return "Branch and head no longer match. Preserved work remains on the original run; an authorized operator may request an assessment retry." if state == "branch_mismatch"
      return "No automatic retry is scheduled. Preserved work remains on the original run; an authorized operator may request an assessment retry." if state == "waiting"

      "#{recovery.fetch("stop_reason").humanize}. Preserved work remains on the original run; an authorized operator may request an assessment retry."
    end

    def denial_guidance
      release_condition = {
        "operator_recovery_authorization_withdrawn" => "Ask an account or project owner to grant this operator permission to run agents.",
        "operator_recovery_paused" => "Resume the paused account, project, or issue before requesting recovery.",
        "operator_recovery_source_untrusted" => "Restore the source issue to the project's trusted-user allowlist before requesting recovery.",
        "operator_recovery_cost_budget_exhausted" => "Increase or reset the project's hard cost budget before requesting recovery."
      }.fetch(admission_reason)

      "Preserved work remains on the original run. #{release_condition}"
    end
  end
end
