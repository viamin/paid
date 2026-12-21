# frozen_string_literal: true

module PartialCloseouts
  # Durable, idempotent recovery state for the post-push source-closure gate.
  # @spec PARTIAL-CLOSEOUT-044 PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-061 PARTIAL-CLOSEOUT-060
  class SourceClosureRecovery
    AUTOMATIC_CLAIM = Object.new.freeze
    KEY = "source_closure_recovery"
    RETRY_DELAY = 10.minutes

    # Read persisted limits rather than an association cached before a settings change.
    # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061
    def self.project_limits(agent_run)
      Project.uncached do
        Project.select(:id, :source_closure_automatic_max_attempts, :source_closure_operator_max_attempts)
          .find(agent_run.project_id)
      end
    end

    def self.park!(...) = new(...).park!
    def self.claim!(...) = new(...).claim!
    def self.release_claim!(...) = new(...).release_claim!
    def self.record_assessment_request!(...) = new(...).record_assessment_request!
    def self.operator_admission(...) = new(...).operator_admission
    def self.claim_active?(...) = new(...).claim_active?

    def self.record_denial!(agent_run:, reason:)
      new(agent_run:).record_denial!(reason)
    end

    def initialize(agent_run:, category: nil, attempts: nil, now: Time.current, expected_recovery_attempt: nil,
      operator: AUTOMATIC_CLAIM, auto_retry: true)
      @agent_run = agent_run
      @category = category
      @attempts = attempts
      @now = now
      @expected_recovery_attempt = expected_recovery_attempt
      @operator = operator
      @auto_retry = auto_retry
    end

    def park!
      agent_run.with_lock do
        agent_run.reload
        recovery = state.merge(
          "failed_step" => "assess_source_closure",
          "branch_name" => agent_run.branch_name,
          "commit_sha" => agent_run.result_commit_sha,
          "attempts" => attempts,
          "failure_category" => category,
          "claimed_at" => nil,
          "next_retry_at" => next_retry_at,
          "stop_reason" => stop_reason_for_parking
        )
        agent_run.update!(status: "waiting_recovery", reconciliation: agent_run.reconciliation.merge(KEY => recovery)) unless agent_run.finished?
      end
    end

    def claim!
      claimed = agent_run.with_lock do
        agent_run.reload
        next false unless agent_run.waiting_recovery? && claim_available?
        next false if @expected_recovery_attempt && state.fetch("recovery_attempt", 0).to_i != @expected_recovery_attempt
        next stop!(budget_exhausted_reason) unless budget_available?

        admission = SourceClosureRecoveryAdmission.call(agent_run:, operator: @operator, operator_claim: operator_claim?)
        next stop!(admission.reason) unless admission.allowed

        agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => state.merge(
          "claimed_at" => now.iso8601,
          "recovery_attempt" => state.fetch("recovery_attempt", 0).to_i + 1,
          "automatic_recovery_attempt" => automatic_attempts,
          attempt_key => attempts_for_claim + 1,
          "stop_reason" => nil,
          "next_retry_at" => nil
        )))
        true
      end
      claimed
    end

    def record_assessment_request!
      agent_run.with_lock do
        agent_run.reload
        return false if state.empty?

        agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => state.merge(
          "assessment_request_count" => state.fetch("assessment_request_count", 0).to_i + 1,
          "last_assessment_request_at" => now.iso8601
        )))
        true
      end
    end

    # Retains a denied operator request's disposition on the original run so
    # the record, not only the request response, explains why it is blocked.
    # @spec PARTIAL-CLOSEOUT-066
    def record_denial!(reason)
      agent_run.with_lock do
        agent_run.reload
        return false unless agent_run.waiting_recovery? && claim_available?
        return false if reason.blank?

        agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => state.merge("stop_reason" => reason)))
        true
      end
    end

    # @spec PARTIAL-CLOSEOUT-066
    def operator_admission
      return denied_admission("not_waiting_recovery") unless agent_run.waiting_recovery?
      return denied_admission("operator_recovery_claimed") unless claim_available?
      return denied_admission(budget_exhausted_reason) unless budget_available?

      SourceClosureRecoveryAdmission.read_only(agent_run:, operator: @operator, operator_claim: true)
    end

    def claim_active? = !claim_available?

    def release_claim!
      released = agent_run.with_lock do
        agent_run.reload
        return false unless state["recovery_attempt"].to_i == @attempts.to_i

        agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => state.merge("claimed_at" => nil)))
        true
      end
      released
    end

    private

    attr_reader :agent_run, :category, :now

    def state = agent_run.reconciliation.to_h.fetch(KEY, {})
    def attempts = @attempts || state.fetch("attempts", 0).to_i + 1

    def operator_claim? = @operator != AUTOMATIC_CLAIM

    def attempt_key = operator_claim? ? "operator_recovery_attempt" : "automatic_recovery_attempt"

    def configured_limits = @configured_limits ||= self.class.project_limits(agent_run)

    def maximum_attempts
      operator_claim? ? configured_limits.effective_source_closure_operator_max_attempts :
        configured_limits.effective_source_closure_automatic_max_attempts
    end

    def budget_available? = attempts_for_claim < maximum_attempts

    def attempts_for_claim
      return state.fetch(attempt_key, 0).to_i if operator_claim?

      automatic_attempts
    end

    def automatic_attempts
      return state.fetch("automatic_recovery_attempt").to_i if state.key?("automatic_recovery_attempt")

      state.fetch("recovery_attempt", 0).to_i
    end

    def next_retry_at
      return nil unless @auto_retry && automatic_attempts < configured_limits.effective_source_closure_automatic_max_attempts

      (now + RETRY_DELAY).iso8601
    end

    def stop!(reason)
      recovery = state.merge(
        "claimed_at" => nil,
        "next_retry_at" => nil,
        "stop_reason" => reason
      )
      recovery["automatic_recovery_attempt"] = automatic_attempts unless operator_claim?
      agent_run.update!(reconciliation: agent_run.reconciliation.merge(KEY => recovery))
      false
    end

    def budget_exhausted_reason
      operator_claim? ? "operator_recovery_budget_exhausted" : "automatic_recovery_budget_exhausted"
    end

    def denied_admission(reason) = SourceClosureRecoveryAdmission.denied(reason)

    def stop_reason_for_parking
      return "automatic_recovery_budget_exhausted" if automatic_attempts >= configured_limits.effective_source_closure_automatic_max_attempts

      state["stop_reason"]
    end

    def claim_available?
      state["claimed_at"].blank? || Time.zone.parse(state.fetch("claimed_at")) <= now - RETRY_DELAY
    rescue ArgumentError
      true
    end
  end
end
