# frozen_string_literal: true

class ExecutionResourceReconciliationJob < ApplicationJob # @spec CONTAINER-RUNTIME-033
  include GoodJob::ActiveJobExtensions::Concurrency

queue_as :within_30_seconds

  LEGACY_CLEANUP_BATCH_SIZE = 25

  good_job_control_concurrency_with(
    total_limit: 1,
    enqueue_limit: 1,
    key: "execution_resource_reconciliation"
  )

  # @spec CONTAINER-RUNTIME-036
  def perform
    current_error = nil
    begin
      result = ExecutionRunners::ResourceReconciler.call
    rescue ApplicationJob::PerformTimeoutError
      raise
    rescue StandardError => error
      current_error = error
      Rails.logger.warn(message: "execution_resources.current_reconciliation_failed", error_class: error.class.name)
    end
    legacy_attempted = reconcile_legacy_resources
    raise current_error if current_error

    Rails.logger.info(
      message: "execution_resources.reconciliation_complete",
      **result,
      legacy_attempted: legacy_attempted
    )
  end

  private

  def reconcile_legacy_resources
    attempted = 0
    ExecutionResource.environments.due_for_cleanup.where(runner_type: "local_docker")
      .includes(:agent_run).find_each do |resource|
      attempted += 1 if retry_legacy_cleanup(resource)
      break if attempted >= LEGACY_CLEANUP_BATCH_SIZE
    rescue ApplicationJob::PerformTimeoutError
      raise
    rescue StandardError => error
      log_legacy_failure(resource, error)
    end
    attempted
  end

  def retry_legacy_cleanup(resource)
    run = resource.agent_run
    return false unless run

    run.with_lock("FOR UPDATE SKIP LOCKED") do
      resource.reload
      next false unless due_legacy_resource?(resource) && resource.agent_run_id == run.id
      next false unless run.finished? && !run.status.in?(AgentRun::DEDUP_BLOCKING_STATUSES) && !run.container_retained?

      if resource.host != run.workspace_volume_host ||
          (run.container_id.present? && run.container_id != resource.identifier)
        Rails.logger.warn(message: "execution_resources.legacy_cleanup_identity_mismatch",
          execution_resource_id: resource.id, agent_run_id: run.id)
        next false
      end

      perform_legacy_cleanup(resource, run)
      true
    end
  rescue ActiveRecord::RecordNotFound
    false # The owner was removed or is locked by another operation.
  end

  def perform_legacy_cleanup(resource, run)
    AgentRunResourceJanitorJob.perform_now(run.id, execution_resource_id: resource.id)
  rescue ApplicationJob::PerformTimeoutError
    raise
  rescue StandardError => error
    resource.reload
    resource.record_cleanup_failure!(error: error) if due_legacy_resource?(resource)
    log_legacy_failure(resource, error)
  end

  def due_legacy_resource?(resource)
    resource.environment? && resource.runner_type == "local_docker" && resource.cleanup_pending? &&
      (resource.next_cleanup_at.nil? || resource.next_cleanup_at <= Time.current)
  end

  def log_legacy_failure(resource, error)
    Rails.logger.warn(message: "execution_resources.legacy_cleanup_failed",
      execution_resource_id: resource.id, error_class: error.class.name)
  end
end
