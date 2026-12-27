# frozen_string_literal: true

module CloseoutVerifications
  # Reviewed execution allowance, independent of semantic acceptance.
  # @spec STAGED-CLOSEOUT-ADOPTION-015 STAGED-CLOSEOUT-ADOPTION-020
  class RetryPolicy
    MAX_ATTEMPTS = 3
    BACKOFF = 1.minute
    RETRYABLE_OUTCOMES = %w[setup_failed unavailable timeout measurement_failed measurement_unknown].freeze
    DEFAULT_POLICY = {
      "max_attempts" => 2,
      "max_renewals" => 1,
      "renewal_backoff_seconds" => BACKOFF.to_i,
      "retryable_outcomes" => RETRYABLE_OUTCOMES,
      "evidence_validity" => "time_bound"
    }.freeze
    State = Data.define(:generation, :reason, :attempts, :max_attempts, :eligible_after,
      :renewals, :max_renewals, :failure_attempts)

    def self.limit(raw)
      return unless raw.is_a?(Hash)

      value = policy(raw).fetch("max_attempts", 1)
      parsed = Integer(value.to_s, 10)
      parsed if (1..MAX_ATTEMPTS).cover?(parsed)
    rescue ArgumentError, TypeError
      nil
    end

    # @spec STAGED-CLOSEOUT-ADOPTION-021
    def self.default_policy = DEFAULT_POLICY.deep_dup

    def self.valid?(raw)
      maximum = limit(raw)
      return false unless maximum
      values = policy(raw)
      validity = validity(values)
      return false unless validity.in?(%w[time_bound version_bound])
      outcomes = raw.stringify_keys.fetch("retryable_outcomes", [])
      return false unless outcomes.is_a?(Array) && outcomes.all? { |value| value.is_a?(String) && value.in?(RETRYABLE_OUTCOMES) }
      return true unless modern_policy?(raw)

      renewals = Integer(values.fetch("max_renewals", 0).to_s, 10)
      backoff = Integer(values.fetch("renewal_backoff_seconds", BACKOFF.to_i).to_s, 10)
      (0..MAX_ATTEMPTS).cover?(renewals) && maximum + renewals <= MAX_ATTEMPTS && backoff.positive?
    rescue ArgumentError, TypeError
      false
    end

    def self.for(mapping:, run:, current_result: nil, history: nil, repair_ready: false)
      maximum = limit(policy_for(mapping))
      return State.new(nil, "retry_policy_invalid", 0, nil, nil, 0, nil, 0) unless maximum && valid?(policy_for(mapping))
      return State.new(0, nil, 0, maximum, nil, 0, renewal_limit(mapping), 0) unless run

      return legacy_state(mapping:, run:, current_result:, maximum:) unless separate_budgets?(mapping)

      separate_state(mapping:, run:, current_result:, history: Array(history || run), maximum:, repair_ready:)
    end

    def self.legacy_state(mapping:, run:, current_result:, maximum:)
      attempts = run.closeout_verification_generation + 1
      reason = if run.status.in?(%w[queued running])
        "verification_in_progress"
      elsif run.status == "cancelled"
        "retry_cancelled"
      elsif current?(run, current_result)
        "result_current"
      elsif attempts >= maximum
        "retry_exhausted"
      elsif run.completed_at.nil? || run.completed_at > Time.current
        "completion_time_unavailable"
      elsif run.verification_result.dig("closeout_verification", "technical_evidence", "cleanup", "completed") == false
        "cleanup_required"
      end
      return State.new(nil, reason, attempts, maximum, nil, 0, nil, 0) if reason

      eligible_after = run.completed_at + BACKOFF
      return State.new(nil, "retry_backoff", attempts, maximum, eligible_after, 0, nil, 0) if eligible_after > Time.current

      State.new(attempts, nil, attempts, maximum, eligible_after, 0, nil, 0)
    end

    def self.separate_state(mapping:, run:, current_result:, history:, maximum:, repair_ready:)
      attempts = run.closeout_verification_generation + 1
      renewals = [ history.count { |candidate| successful?(candidate) } - 1, 0 ].max
      failures = history.count { |candidate| terminal?(candidate) && !successful?(candidate) }
      return state(nil, "verification_in_progress", attempts, maximum, renewals, mapping, failures) if run.status.in?(%w[queued running])
      return state(nil, "retry_cancelled", attempts, maximum, renewals, mapping, failures) if run.status == "cancelled"
      return state(nil, "result_current", attempts, maximum, renewals, mapping, failures) if current?(run, current_result)
      return state(nil, "completion_time_unavailable", attempts, maximum, renewals, mapping, failures) if run.completed_at.nil? || run.completed_at > Time.current
      return state(nil, "cleanup_required", attempts, maximum, renewals, mapping, failures) if cleanup_incomplete?(run, mapping:)
      if successful?(run) && (blocker = renewal_blocker_for(run, current_result:))
        return state(nil, blocker, attempts, maximum, renewals, mapping, failures)
      end

      reason = if successful?(run)
        "renewal_exhausted" if renewals >= renewal_limit(mapping)
      elsif failures >= maximum
        "failure_retry_exhausted"
      end
      return state(nil, reason, attempts, maximum, renewals, mapping, failures) if reason
      return state(nil, "retry_exhausted", attempts, maximum, renewals, mapping, failures) if attempts >= MAX_ATTEMPTS
      if !successful?(run) && (blocker = failure_blocker_for(run, mapping:, repair_ready:))
        return state(nil, blocker, attempts, maximum, renewals, mapping, failures)
      end

      eligible_after = run.completed_at + renewal_backoff(mapping)
      return state(nil, "retry_backoff", attempts, maximum, renewals, mapping, failures, eligible_after) if eligible_after > Time.current

      state(history.map(&:closeout_verification_generation).max + 1, nil, attempts, maximum, renewals, mapping, failures, eligible_after)
    end

    def self.separate_budgets?(mapping) = modern_policy?(policy_for(mapping))
    # Receipt bindings follow the mapping as reviewed, so a later policy-only
    # amendment never changes which recorded evidence remains usable.
    # @spec STAGED-CLOSEOUT-ADOPTION-021
    def self.reviewed_receipt_bindings?(mapping) = modern_policy?(mapping.retry_policy)
    def self.modern_policy?(raw)
      return false unless raw.is_a?(Hash)

      policy(raw).key?("max_renewals") || validity(raw) == "version_bound" || raw.stringify_keys.key?("retryable_outcomes")
    end
    def self.policy(raw) = raw.stringify_keys.compact_blank
    def self.validity(raw) = policy(raw).fetch("evidence_validity", "time_bound")
    def self.version_bound?(mapping) = validity(policy_for(mapping)) == "version_bound"
    def self.renewal_limit(mapping) = policy(policy_for(mapping)).fetch("max_renewals", 0).to_i
    def self.renewal_backoff(mapping) = policy(policy_for(mapping)).fetch("renewal_backoff_seconds", BACKOFF.to_i).to_i.seconds
    def self.terminal?(run) = run.status.in?(%w[completed failed timeout])
    def self.successful?(run) = run.verification_result.dig("closeout_verification", "outcome").in?(%w[passed observed])
    def self.current?(run, current_result)
      projected = current_result.is_a?(Hash) ? current_result.fetch("current", false) : current_result
      run.status == "completed" && (projected.nil? ? Evidence.current_for_run?(run) : projected)
    end
    def self.cleanup_incomplete?(run, mapping:)
      receipt = run.verification_result.fetch("closeout_verification", {}).to_h
      completed = receipt.dig("technical_evidence", "cleanup", "completed")
      return false if completed == true
      return true if completed == false
      if mapping.execution_path == "technical_prerequisite" && receipt["outcome"] == "unavailable" &&
          receipt.dig("technical_evidence", "cleanup", "attempted") == false &&
          receipt.dig("technical_evidence", "cleanup", "reason") == "environment_not_provisioned" &&
          run.container_id.blank? && run.worktree_path.blank?
        return false
      end

      # Trusted read-only measurements own no container to clean up. Require
      # their actual terminal attempt binding rather than inventing cleanup.
      !(mapping.execution_path == "trusted_measurement" && run.closeout_measurement_attempt_id.present? &&
        receipt["measurement_attempt_id"] == run.closeout_measurement_attempt_id &&
        receipt["measurement_status"].in?(%w[succeeded failed unknown]))
    end

    def self.failure_blocker_for(run, mapping:, repair_ready:)
      receipt = run.verification_result.fetch("closeout_verification", {}).to_h
      outcome = run.status == "timeout" ? "timeout" : receipt["outcome"]
      if mapping.execution_path == "trusted_measurement"
        outcome = "measurement_failed" if outcome == "failed" && receipt["measurement_status"] == "failed"
        outcome = "measurement_unknown" if outcome == "unknown" && receipt["measurement_status"] == "unknown"
      end
      reviewed = policy(policy_for(mapping)).fetch("retryable_outcomes", [])
      return "failure_diagnosis_required" unless reviewed.include?(outcome)
      return "failure_repair_required" if receipt.dig("technical_evidence", "setup_action").present? && !repair_ready

      nil
    end

    def self.renewal_blocker_for(run, current_result:)
      return Evidence.renewal_blocker_for_record(current_result) if current_result.is_a?(Hash)

      Evidence.renewal_blocker_for(run)
    end

    def self.state(generation, reason, attempts, maximum, renewals, mapping, failures, eligible_after = nil)
      State.new(generation, reason, attempts, maximum, eligible_after, renewals, renewal_limit(mapping), failures)
    end

    def self.policy_for(mapping)
      mapping.respond_to?(:effective_retry_policy) ? mapping.effective_retry_policy : mapping.retry_policy
    end
  end
end
