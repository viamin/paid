# frozen_string_literal: true

class TechnicalPrerequisiteValidationSweepJob < ApplicationJob
queue_as :within_5_minutes

  BATCH_SIZE = 100

  # @spec PARTIAL-CLOSEOUT-067
  def perform(after_run_id: nil, through_run_id: nil)
    ids = TenantContext.with_system_access do
      queued = AgentRun.where(goal: AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL,
        synthetic: true, status: "queued")
      through_run_id ||= queued.maximum(:id)
      next [] unless through_run_id

      queued.where("id > ? AND id <= ?", after_run_id.to_i, through_run_id)
        .order(:id).limit(BATCH_SIZE).pluck(:id)
    end
    ProcessRunQueueJob.perform_later if ids.any?
    self.class.perform_later(after_run_id: ids.last, through_run_id:) if ids.size == BATCH_SIZE
  end
end
