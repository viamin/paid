# frozen_string_literal: true

# @spec STAGED-CLOSEOUT-ADOPTION-011 STAGED-CLOSEOUT-ADOPTION-015
class CloseoutVerificationJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

  queue_as :low_priority
  self.perform_timeout = 20.minutes
  self.enqueue_after_transaction_commit = false

  # A live-target retry may be observed by overlapping callbacks and sweeps.
  # GoodJob owns the pending-delivery lease; a finished delivery is deliberately
  # not retained, so re-observation can recover a lost handoff.
  good_job_control_concurrency_with(
    total_limit: 1,
    enqueue_limit: 1,
    key: -> { "closeout_verification_delivery_#{arguments.first}" }
  )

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
