# frozen_string_literal: true

require "temporalio/client"

# Monitors Temporal poll workflows and restarts any that are not running
# or appear stuck (RUNNING but not completing poll cycles).
#
# Catches failures caused by:
# - Nondeterminism errors after deploys (workflow RUNNING but stuck replaying)
# - Uncaught bugs in workflow code
# - Crashed workers or connection issues
#
# Staleness detection: even if a workflow reports RUNNING, it may be stuck
# (e.g., nondeterminism errors during replay). The poll workflow updates
# `project.last_polled_at` after each major step (fetch issues, detect
# labels, scans) via RecordPollHeartbeatActivity, so the timestamp
# reflects last forward progress — not just cycle completion. If that
# timestamp, the latest Temporal activity heartbeat, the latest activity the
# workflow scheduled, and the current run's start all exceed
# `3 * poll_interval + 3 minutes`, the workflow is restarted.
#
# Scheduled via GoodJob cron every 5 minutes.
class PollWorkflowHealthCheckJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

queue_as :within_30_seconds

  good_job_control_concurrency_with(
    total_limit: 1,
    enqueue_limit: 1,
    key: "poll_workflow_health_check"
  )

  def perform
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    checked = 0
    restarted = 0

    Project.active.where("poll_interval_seconds > 0").find_each do |project|
      checked += 1
      restarted += 1 if check_and_heal(project)
    rescue => e
      Rails.logger.error(
        message: "temporal_worker.health_check_failed",
        project_id: project.id,
        error: e.message
      )
    end

    duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000).round
    Rails.logger.info(
      message: "temporal_worker.health_check_completed",
      projects_checked: checked,
      projects_restarted: restarted,
      duration_ms: duration_ms
    )
  end

  private

  RESTARTABLE_STATUSES = [
    Temporalio::Client::WorkflowExecutionStatus::FAILED,
    Temporalio::Client::WorkflowExecutionStatus::TERMINATED,
    Temporalio::Client::WorkflowExecutionStatus::TIMED_OUT,
    Temporalio::Client::WorkflowExecutionStatus::COMPLETED,
    :not_found
  ].freeze

  def check_and_heal(project)
    status = ProjectWorkflowManager.workflow_status(project)

    if status[:running]
      return check_stale_running(project, status)
    end

    return unless RESTARTABLE_STATUSES.include?(status[:status])

    # Record the unhealthy state before re-checking
    WorkflowState.record_polling_status(
      project,
      status: map_temporal_status(status[:status]),
      error_message: "Workflow in #{map_temporal_status(status[:status])} state"
    )

    # Re-check to reduce race conditions with other lifecycle operations
    latest_status = ProjectWorkflowManager.workflow_status(project)
    return if latest_status[:running]
    return unless RESTARTABLE_STATUSES.include?(latest_status[:status])

    restart_workflow(project, reason: "health check: was #{latest_status[:status]}")
  end

  # @spec TEMPORAL-ORCHESTRATION-026
  def check_stale_running(project, status)
    return unless project.poll_stale_with_recheck?
    # Each signal is server-observed workflow progress that persisted step
    # progress can lag while the poll worker is saturated: a heartbeat, an
    # activity the workflow just scheduled (it is waiting for a worker slot,
    # and a restart would only discard its place), or a run that has not yet
    # had time to record a step. Retries keep their original scheduled time.
    progress_at = status.values_at(:last_activity_heartbeat_at, :last_activity_scheduled_at, :started_at).compact.max
    return if progress_at && progress_at >= project.poll_staleness_window.ago

    reason = "health check: stale RUNNING (last polled #{project.last_polled_at})"

    WorkflowState.record_polling_status(
      project,
      status: "running",
      restart_reason: reason
    )

    restart_workflow(
      project,
      reason: reason,
      log_message: "temporal_worker.poll_workflow_stale_running"
    )
  end

  def restart_workflow(project, reason:, log_message: "temporal_worker.poll_workflow_not_running")
    Rails.logger.warn(
      message: log_message,
      project_id: project.id,
      reason: reason
    )

    restarted = ProjectWorkflowManager.restart_polling(project, reason: reason)

    Rails.logger.info(
      message: "temporal_worker.poll_workflow_restarted",
      project_id: project.id
    ) if restarted

    restarted
  end

  # Maps Temporal workflow execution statuses to WorkflowState status strings.
  def map_temporal_status(temporal_status)
    case temporal_status
    when Temporalio::Client::WorkflowExecutionStatus::FAILED then "failed"
    when Temporalio::Client::WorkflowExecutionStatus::TERMINATED then "cancelled"
    when Temporalio::Client::WorkflowExecutionStatus::TIMED_OUT then "timed_out"
    when Temporalio::Client::WorkflowExecutionStatus::COMPLETED then "completed"
    when :not_found then "failed"
    else "failed"
    end
  end
end
