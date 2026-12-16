# frozen_string_literal: true

class PartialCloseoutProjectionReconciliationSweepJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

queue_as :within_5_minutes
  RECOVERY_INBOX_BATCH_LIMIT = 500

  good_job_control_concurrency_with(
    total_limit: 1,
    enqueue_limit: 1,
    key: "partial_closeout_projection_reconciliation_sweep"
  )

  # @spec PARTIAL-CLOSEOUT-042
  def perform
    @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @projects_checked = 0
    @projects_enqueued = 0
    @recovery_runs_reconciled = 0
    @recovery_inbox_remaining = RECOVERY_INBOX_BATCH_LIMIT
    TenantContext.with_system_access do
      Project.includes(account: :tenant_setting).find_in_batches do |projects|
        reconcile_source_closure_recovery_inbox(projects)
        reconcile(projects.select { |project| projection_enabled?(project) })
      end
    end
    log_completion
  end

  private

  def projection_enabled?(project)
    FeatureFlags.enabled?(:partial_closeout_lane_read_model, project:)
  end

  def reconcile(projects)
    return if projects.empty?

    @projects_checked += projects.size
    checkpoints = PartialCloseoutProjection.where(project_id: projects.map(&:id)).index_by(&:project_id)
    snapshots = Issues::PartialCloseoutProjectionInputWatermark.for_projects(projects)
    projects.each { |project| enqueue_if_stale(project, checkpoints[project.id], snapshots.fetch(project.id)) }
  end

  # @spec OPERATOR-INBOX-031
  def reconcile_source_closure_recovery_inbox(projects)
    return if @recovery_inbox_remaining.zero?

    blocked_source_closure_runs(projects).find_each(batch_size: 100) do |agent_run|
      TenantContext.with(agent_run.project.account) do
        PartialCloseouts::SourceClosureRecoveryInbox.reconcile!(agent_run:)
        @recovery_runs_reconciled += 1
        @recovery_inbox_remaining -= 1
      end
    end
  end

  def blocked_source_closure_runs(projects)
    key = PartialCloseouts::SourceClosureRecovery::KEY
    AgentRun.includes(project: :account).where(project: projects, status: "waiting_recovery")
      .where.not(id: source_closure_notification_subject_ids)
      .where("reconciliation ? :key", key:)
      .where(<<~SQL.squish, key, key, key, key)
        reconciliation -> ? ->> 'failure_category' = 'branch_mismatch'
        OR (reconciliation -> ? ->> 'claimed_at' IS NULL AND
          (reconciliation -> ? ->> 'stop_reason' IS NOT NULL OR
            reconciliation -> ? ->> 'next_retry_at' IS NULL))
      SQL
      .limit(@recovery_inbox_remaining)
  end

  def source_closure_notification_subject_ids
    Notification.where(source: PartialCloseouts::SourceClosureRecoveryInbox::SOURCE, subject_type: "AgentRun")
      .where(resolved_at: nil).where.not(subject_id: nil)
      .select(:subject_id)
  end

  def enqueue_if_stale(project, checkpoint, input_snapshot)
    return if checkpoint&.computed_at? && checkpoint.input_watermark == input_snapshot.watermark &&
      checkpoint.input_fingerprint == input_snapshot.fingerprint

    RecomputePartialCloseoutProjectionJob.perform_later(project.id)
    @projects_enqueued += 1
  end

  def log_completion
    duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started_at) * 1_000).round
    Rails.logger.info(
      message: "partial_closeout_projection.reconciliation_sweep_completed",
      projects_checked: @projects_checked,
      projects_enqueued: @projects_enqueued,
      recovery_runs_reconciled: @recovery_runs_reconciled,
      duration_ms:
    )
  end
end
