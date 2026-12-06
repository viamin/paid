# frozen_string_literal: true

# Inheritance retains the existing run tenant resolution and concurrency key.
# @spec AUTO-MERGE-015
class ReassessAutomaticConflictScopeJob < ReassessConflictRepairScopeJob
  SCOPE_RECOVERY_PROTOCOL = 1
  self.enqueue_after_transaction_commit = false
  self.perform_timeout = 45
  self.max_attempts = 1

  def perform(agent_run_id)
    run = AgentRun.find_by(id: agent_run_id)
    return unless run

    request = run.external_metadata[ConflictRepairs::AutomaticScopeRecovery::METADATA_KEY]
    return unless request.is_a?(Hash) && request["job_id"] == job_id && request["status"] == "queued"

    update_request(run, "running")
    requester = User.find_by(id: request["requested_by_id"])
    result = ConflictRepairs::AutomaticScopeReassessment.call(agent_run: run, requested_by: requester)
    update_request(run, result.evidence&.status || "refused", reason: result.reason)
  rescue PerformTimeoutError
    update_request(run, "unavailable", reason: "perform_timeout") if run
  rescue StandardError => error
    update_request(run, "failed", reason: error.class.name) if run
    raise
  end

  private

  def update_request(run, status, reason: nil)
    run.with_lock do
      request = run.external_metadata.fetch(ConflictRepairs::AutomaticScopeRecovery::METADATA_KEY)
      return unless request["job_id"] == job_id

      request = request.merge("status" => status, "reason" => reason, "updated_at" => Time.current.iso8601)
      run.update!(external_metadata: run.external_metadata.merge(ConflictRepairs::AutomaticScopeRecovery::METADATA_KEY => request))
    end
  end
end
