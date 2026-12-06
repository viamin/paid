# frozen_string_literal: true

# Inheritance retains the existing run tenant resolution and concurrency key.
# @spec AUTO-MERGE-015
class ReassessAutomaticConflictScopeJob < ReassessConflictRepairScopeJob
  SCOPE_RECOVERY_PROTOCOL = 2
  self.enqueue_after_transaction_commit = false
  self.perform_timeout = 45
  self.max_attempts = 1

  def perform(agent_run_id)
    run = AgentRun.find_by(id: agent_run_id)
    return unless run

    request = reserve_execution_attempt(run)
    return unless request

    requester = User.find_by(id: request["requested_by_id"])
    result = ConflictRepairs::AutomaticScopeReassessment.call(agent_run: run, requested_by: requester)
    finish_result(run, result)
  rescue PerformTimeoutError
    retry_or_stop(run, "transient_harness_timeout", "perform_timeout") if run
  rescue AgentHarness::TimeoutError
    retry_or_stop(run, "transient_harness_timeout", "agent_harness_timeout") if run
  rescue Faraday::Error
    retry_or_stop(run, "transient_transport", "provider_transport_failure") if run
  rescue StandardError => error
    update_request(run, "failed", reason: error.class.name) if run
    raise
  end

  private

  def reserve_execution_attempt(run)
    run.with_lock do
      request = run.external_metadata.fetch(ConflictRepairs::AutomaticScopeRecovery::METADATA_KEY)
      return unless request["job_id"] == job_id && request["status"] == "queued"
      request = legacy_execution_budget(request)
      return stop_request(run, request, "transient_retry_exhausted", "execution_window_elapsed") if execution_window_elapsed?(request)
      return stop_request(run, request, "transient_retry_exhausted", "execution_budget_exhausted") if attempts_exhausted?(request)

      attempt = request.fetch("attempts_consumed", 0) + 1
      request = request.merge("status" => "running", "attempts_consumed" => attempt,
        "attempts" => Array(request["attempts"]) + [ { "number" => attempt, "job_id" => job_id, "reserved_at" => Time.current.iso8601 } ],
        "updated_at" => Time.current.iso8601)
      run.update!(external_metadata: run.external_metadata.merge(ConflictRepairs::AutomaticScopeRecovery::METADATA_KEY => request))
      request
    end
  end

  def legacy_execution_budget(request)
    return request if request.key?("deadline_at")

    request.merge(
      "deadline_at" => (Time.iso8601(request.fetch("admitted_at")) + ConflictRepairs::AutomaticScopeRecovery::EXECUTION_WINDOW).iso8601,
      "max_execution_attempts" => [ request.fetch("max_execution_attempts", 1), 1 ].min,
      "attempts_consumed" => request.fetch("attempts_consumed", 0),
      "attempts" => request.fetch("attempts", [])
    )
  end

  def finish_result(run, result)
    category = failure_category(result)
    return retry_or_stop(run, category, result.evidence.explanation) if transient_failure?(category)

    update_request(run, result.evidence&.status || "refused",
      reason: result.reason || result.evidence&.explanation, failure_category: category)
  end

  def retry_or_stop(run, category, reason)
    run.with_lock do
      request = run.external_metadata.fetch(ConflictRepairs::AutomaticScopeRecovery::METADATA_KEY)
      return unless request["job_id"] == job_id
      return stop_request(run, request, "transient_retry_exhausted", reason) if execution_window_elapsed?(request) || attempts_exhausted?(request)
      unless ConflictRepairs::ScopeRecoveryConsumers.ready?
        return stop_request(run, request, "consumer_capability_unavailable", "compatible_scope_consumers_unavailable",
          status: "refused", next_action: "restore_compatible_scope_recovery_consumers")
      end

      successor = self.class.new(run.id)
      delay = retry_delay(request)
      updated = request.merge("job_id" => successor.job_id, "status" => "queued", "reason" => reason,
        "failure_category" => category, "retry_at" => (Time.current + delay).iso8601, "updated_at" => Time.current.iso8601)
      run.update!(external_metadata: run.external_metadata.merge(ConflictRepairs::AutomaticScopeRecovery::METADATA_KEY => updated))
      raise ActiveJob::EnqueueError, "Scope recovery retry enqueue aborted" unless successor.enqueue(wait: delay)
    end
  end

  def update_request(run, status, reason: nil, failure_category: nil)
    run.with_lock do
      request = run.external_metadata.fetch(ConflictRepairs::AutomaticScopeRecovery::METADATA_KEY)
      return unless request["job_id"] == job_id

      request = request.merge("status" => status, "reason" => reason, "failure_category" => failure_category,
        "updated_at" => Time.current.iso8601).compact
      run.update!(external_metadata: run.external_metadata.merge(ConflictRepairs::AutomaticScopeRecovery::METADATA_KEY => request))
    end
  end

  def stop_request(run, request, category, reason, status: "exhausted", next_action: "inspect_transient_scope_recovery")
    request = request.merge("status" => status, "reason" => reason, "failure_category" => category,
      "next_action" => next_action, "updated_at" => Time.current.iso8601)
    run.update!(external_metadata: run.external_metadata.merge(ConflictRepairs::AutomaticScopeRecovery::METADATA_KEY => request))
    nil
  end

  def execution_window_elapsed?(request)
    Time.current >= Time.iso8601(request.fetch("deadline_at"))
  end

  def attempts_exhausted?(request)
    request.fetch("attempts_consumed", 0) >= request.fetch("max_execution_attempts", ConflictRepairs::AutomaticScopeRecovery::MAX_EXECUTION_ATTEMPTS)
  end

  def retry_delay(request)
    attempt = request.fetch("attempts_consumed", 0)
    (2**attempt).seconds + rand(0..attempt).seconds
  end

  def transient_failure?(category)
    category.in?(%w[transient_harness_timeout transient_provider transient_transport])
  end

  def failure_category(result)
    return unless result.evidence&.status == "unavailable"

    explanation = result.evidence.explanation.to_s
    return "deterministic_incomplete" if explanation.match?(/truncated|incomplete/i)
    return "authentication_failure" if explanation.match?(/AuthenticationError/)
    return "transient_harness_timeout" if explanation.match?(/TimeoutError/)
    return "transient_provider" if explanation.match?(/Provider comparison evidence was unavailable/)

    "deterministic_unavailable"
  end
end
