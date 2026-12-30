# frozen_string_literal: true

class PartialCloseoutProjectionReconciliationSweepJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

queue_as :within_5_minutes
  RECOVERY_INBOX_BATCH_LIMIT = 500
  AUTO_RESUMPTION_LIMIT = 5
  CLAIM_CURSOR_KEY = "partial_closeout_projection/last_claim_checked"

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
      reconcile_overdue_schedules
      reconcile_timed_out_claims
      @recovery_runs_resumed = resume_source_closure_recovery
      Project.includes(account: :tenant_setting).find_in_batches do |projects|
        reconcile_source_closure_recovery_inbox(projects)
        reconcile(projects.select { |project| projection_enabled?(project) })
      end
    end
    log_completion
  end

  private

  # @spec AGENT-RETRY-020
  def reconcile_overdue_schedules
    recovery = PartialCloseouts::SourceClosureRecovery
    candidates = AgentRun.where(status: "waiting_recovery")
      .where("reconciliation -> ? ->> 'next_retry_at' IS NOT NULL", recovery::KEY)
      .includes(project: :account)
    candidates.find_each(batch_size: 100) do |run|
      marker = run.reconciliation.dig(recovery::KEY, "next_retry_at")
      next if marker.blank?

      TenantContext.with(run.project.account) do
        recovery.reconcile_overdue_schedule!(agent_run: run, expected_retry_at: marker)
      end
    end
  end

  # @spec PARTIAL-CLOSEOUT-061
  def reconcile_timed_out_claims
    recovery = PartialCloseouts::SourceClosureRecovery
    candidates = AgentRun.where(status: "waiting_recovery")
      .where("reconciliation -> ? ->> 'claimed_at' IS NOT NULL", recovery::KEY)
      .where("reconciliation -> ? ->> 'next_retry_at' IS NULL", recovery::KEY)
      .includes(project: :account).order(:id).limit(AUTO_RESUMPTION_LIMIT)
    # A live or unreachable workflow must not monopolize every sweep.
    cursor = Rails.cache.read(CLAIM_CURSOR_KEY).to_i
    batch = candidates.where("id > ?", cursor).to_a
    batch = candidates.to_a if batch.empty? && cursor.positive?
    Rails.cache.write(CLAIM_CURSOR_KEY, batch.last.id, expires_in: 1.day) if batch.any?
    cutoff = recovery::RETRY_DELAY.ago
    batch.each do |run|
      claim = run.reconciliation.fetch(recovery::KEY)
      attempt = claim["recovery_attempt"]
      next unless attempt.is_a?(Integer) && attempt.positive?
      next unless expired_claim?(claim["claimed_at"], cutoff)
      next unless SourceClosureRecoveryJob.workflow_status(run.id, attempt) == Temporalio::Client::WorkflowExecutionStatus::TIMED_OUT

      TenantContext.with(run.project.account) do
        recovery.release_timed_out_claim!(agent_run: run, attempt:, claimed_at: claim["claimed_at"])
      end
    rescue Temporalio::Error::RPCError => error
      Rails.logger.warn(message: "source_closure_recovery.status_unavailable", agent_run_id: run.id, code: error.code)
    end
  end

  def expired_claim?(timestamp, cutoff)
    Time.iso8601(timestamp) <= cutoff
  rescue ArgumentError
    false
  end

  # @spec PARTIAL-CLOSEOUT-061
  def resume_source_closure_recovery
    resumed = 0
    candidates = PartialCloseouts::SourceClosureRecovery.automatic_resumption_candidates.includes(project: :account)
    candidates.find_each(batch_size: 25) do |run|
      scheduled = TenantContext.with(run.project.account) do
        PartialCloseouts::SourceClosureRecovery.resume_automatic!(agent_run: run)
      end
      resumed += 1 if scheduled
      break if resumed >= AUTO_RESUMPTION_LIMIT
    end
    resumed
  end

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
    claim_cutoff = PartialCloseouts::SourceClosureRecovery::RETRY_DELAY.ago.iso8601
    AgentRun.includes(project: :account).where(project: projects, status: "waiting_recovery")
      .where.not(id: source_closure_notification_subject_ids)
      .where("reconciliation ? :key", key:)
      .where("(reconciliation -> ? ->> 'claimed_at' IS NULL OR reconciliation -> ? ->> 'claimed_at' <= ?)",
        key, key, claim_cutoff)
      .where("reconciliation -> ? ->> 'next_retry_at' IS NULL", key)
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
      recovery_runs_resumed: @recovery_runs_resumed,
      duration_ms:
    )
  end
end
