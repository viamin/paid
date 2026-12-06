# frozen_string_literal: true

class CloseoutVerificationJob < ApplicationJob
  queue_as :low_priority
  self.perform_timeout = 20.minutes
  self.enqueue_after_transaction_commit = false

  discard_on ActiveRecord::RecordNotFound

  # @spec STAGED-CLOSEOUT-ADOPTION-011
  def perform(agent_run_id, dispatch_id = nil)
    agent_run = AgentRun.find(agent_run_id)
    CloseoutVerifications::Execute.call(agent_run:, dispatch_id:)
  rescue ActiveRecord::RecordNotFound
    raise
  rescue ApplicationJob::PerformTimeoutError => error
    CloseoutVerifications::Execute.record_exception!(agent_run:, error:)
    raise
  rescue StandardError => error
    if agent_run&.status == "running"
      if agent_run.started_at.present?
        CloseoutVerifications::Execute.record_exception!(agent_run:, error:)
      else
        agent_run.with_lock do
          TechnicalPrerequisites::ExecutionAdmission.defer(agent_run:, dispatch_id:, reason: "native_execution_claim_failed")
        end
      end
    end
    raise
  end
end
