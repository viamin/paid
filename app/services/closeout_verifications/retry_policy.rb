# frozen_string_literal: true

module CloseoutVerifications
  # Reviewed execution allowance, independent of semantic acceptance.
  # @spec STAGED-CLOSEOUT-ADOPTION-015 STAGED-CLOSEOUT-ADOPTION-020
  class RetryPolicy
    MAX_ATTEMPTS = 3
    MAX_RENEWALS = 3
    BACKOFF = 1.minute
    State = Data.define(:generation, :reason, :attempts, :max_attempts, :eligible_after,
      :renewals, :max_renewals, :failure_attempts)

    def self.limit(raw)
      return unless raw.is_a?(Hash)

      value = raw.stringify_keys.fetch("max_attempts", 1)
      parsed = Integer(value.to_s, 10)
      parsed if (1..MAX_ATTEMPTS).cover?(parsed)
    rescue ArgumentError, TypeError
      nil
    end

    def self.valid?(raw)
      return false unless limit(raw)
      values = policy(raw)
      validity = validity(values)
      return false unless validity.in?(%w[time_bound version_bound])
      return true unless values.key?("max_renewals")

      renewals = Integer(values.fetch("max_renewals").to_s, 10)
      backoff = Integer(values.fetch("renewal_backoff_seconds", BACKOFF.to_i).to_s, 10)
      (0..MAX_RENEWALS).cover?(renewals) &&
        renewals + limit(values) <= AgentRun::MAX_CLOSEOUT_VERIFICATION_GENERATION && backoff.positive?
    rescue ArgumentError, TypeError
      false
    end

    def self.for(mapping:, run:, current_result: nil, stale_reasons: nil, history: nil)
      maximum = limit(mapping.retry_policy)
      return State.new(nil, "retry_policy_invalid", 0, nil, nil, 0, nil, 0) unless maximum && valid?(mapping.retry_policy)
      return State.new(0, nil, 0, maximum, nil, 0, renewal_limit(mapping), 0) unless run

      return legacy_state(mapping:, run:, current_result:, maximum:) unless separate_budgets?(mapping)
      return state(nil, "retry_history_required", 0, maximum, 0, mapping, 0) if history.nil?

      separate_state(mapping:, run:, current_result:, stale_reasons:, history: Array(history), maximum:)
    end

    def self.legacy_state(mapping:, run:, current_result:, maximum:)
      attempts = run.closeout_verification_generation + 1
      reason = if run.status.in?(%w[queued running])
        "verification_in_progress"
      elsif run.status == "cancelled"
        "retry_cancelled"
      elsif run.status == "completed" && (current_result.nil? ? Evidence.current_for_run?(run) : current_result)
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

    def self.separate_state(mapping:, run:, current_result:, stale_reasons:, history:, maximum:)
      current_result, stale_reasons = evidence_state(run, current_result, stale_reasons)
      attempts = run.closeout_verification_generation + 1
      renewals = [ history.count { |candidate| successful?(candidate) } - 1, 0 ].max
      failures = history.count { |candidate| terminal?(candidate) && !successful?(candidate) }
      return state(nil, "verification_in_progress", attempts, maximum, renewals, mapping, failures) if run.status.in?(%w[queued running])
      return state(nil, "retry_cancelled", attempts, maximum, renewals, mapping, failures) if run.status == "cancelled"
      return state(nil, "result_current", attempts, maximum, renewals, mapping, failures) if current?(run, current_result)
      return state(nil, "completion_time_unavailable", attempts, maximum, renewals, mapping, failures) if run.completed_at.nil? || run.completed_at > Time.current
      return state(nil, "cleanup_required", attempts, maximum, renewals, mapping, failures) if cleanup_incomplete?(run)
      if successful?(run) && stale_reasons != [ "verification_expired" ]
        return state(nil, stale_reasons.first || "evidence_unavailable", attempts, maximum, renewals, mapping, failures)
      end

      reason = if successful?(run)
        "renewal_exhausted" if renewals >= renewal_limit(mapping)
      elsif failures >= maximum
        "failure_retry_exhausted"
      end
      return state(nil, reason, attempts, maximum, renewals, mapping, failures) if reason

      eligible_after = run.completed_at + renewal_backoff(mapping)
      return state(nil, "retry_backoff", attempts, maximum, renewals, mapping, failures, eligible_after) if eligible_after > Time.current

      state(history.map(&:closeout_verification_generation).max + 1, nil, attempts, maximum, renewals, mapping, failures, eligible_after)
    end

    def self.separate_budgets?(mapping) = policy(mapping.retry_policy).key?("max_renewals")
    def self.policy(raw) = raw.stringify_keys.compact_blank
    def self.validity(raw) = policy(raw).fetch("evidence_validity", "time_bound")
    def self.version_bound?(mapping) = validity(mapping.retry_policy) == "version_bound"
    def self.renewal_limit(mapping) = policy(mapping.retry_policy).fetch("max_renewals", 0).to_i
    def self.renewal_backoff(mapping) = policy(mapping.retry_policy).fetch("renewal_backoff_seconds", BACKOFF.to_i).to_i.seconds
    def self.terminal?(run) = run.status.in?(%w[completed failed])
    def self.successful?(run) = run.verification_result.dig("closeout_verification", "outcome").in?(%w[passed observed])
    def self.current?(run, current_result) = run.status == "completed" && (current_result.nil? ? Evidence.current_for_run?(run) : current_result)
    def self.cleanup_incomplete?(run) = run.verification_result.dig("closeout_verification", "technical_evidence", "cleanup", "completed") == false

    def self.evidence_state(run, current_result, stale_reasons)
      return [ current_result, Array(stale_reasons) ] unless current_result.nil?

      record = Evidence.record_for_run(run)
      [ record&.fetch("current", false), record&.fetch("stale_reasons", []) || [] ]
    end

    def self.state(generation, reason, attempts, maximum, renewals, mapping, failures, eligible_after = nil)
      State.new(generation, reason, attempts, maximum, eligible_after, renewals, renewal_limit(mapping), failures)
    end
  end
end
