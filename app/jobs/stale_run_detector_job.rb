# frozen_string_literal: true

require "temporalio/client"

# Reconciles cleaned failed workflows and detects stuck agent runs
# beyond the configured timeout thresholds.
#
# Running runs use adaptive goal-aware thresholds derived from recent healthy
# successful runs, capped by the legacy global timeout.
# Claimed queued runs (temporal_workflow_id set but status still "queued") use
# a shorter threshold since the workflow should progress past the provisioning
# phase within minutes.
# Paused runs use their own threshold so guardrail pauses do not block
# auto-pick forever when nobody manually resumes or terminates them.
#
# Stale claimed/paused runs that have not exhausted their requeue budget are
# automatically unclaimed (temporal_workflow_id cleared) so transient failures
# (e.g. worker restart, temporary resource exhaustion) self-heal.
# Runs that exceed MAX_STALE_REQUEUES are timed out like stale running runs.
#
# Scheduled via GoodJob cron every 5 minutes.
class StaleRunDetectorJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

queue_as :within_30_seconds

  good_job_control_concurrency_with(
    total_limit: 1,
    enqueue_limit: 1,
    key: "stale_run_detector"
  )

  # Extra buffer beyond healthy runtime before declaring a running run stale.
  # Accounts for container provisioning, git clone, push, and PR creation.
  GRACE_PERIOD = AgentRun::STALE_RUNNING_GRACE_PERIOD

  # Shorter threshold for claimed queued runs. Container provisioning + clone
  # should complete well within this window. Using the full agent timeout
  # (70 min) for claimed runs delays detection of stuck runs unnecessarily.
  CLAIMED_TIMEOUT = AgentRun.stale_claimed_timeout

  # Paused runs need a manual decision in the happy path, but should not block
  # PR scanning indefinitely if the pause is never acted on.
  PAUSED_TIMEOUT = AgentRun.stale_paused_timeout

  # Issues with paid_state=in_progress are only eligible for recovery once
  # they've been orphaned for at least this long. Avoids racing with run
  # creation (create_agent_run_activity sets in_progress then enqueues the
  # workflow, which may take a few seconds to produce a visible AgentRun).
  ORPHANED_IN_PROGRESS_AGE = 15.minutes

  # Maximum times a stale claimed run can be automatically unclaimed before
  # being timed out. Prevents infinite retry loops when the underlying
  # issue is persistent (e.g. misconfigured project, missing credentials).
  MAX_STALE_REQUEUES = AgentRun::MAX_STALE_REQUEUES
  MAX_STALE_SKIPS = AgentRun::MAX_STALE_SKIPS
  FAILED_WORKFLOW_CHECK_LIMIT = 5
  TERMINAL_CLEANUP_PHASES = %w[cleanup_execution_environment cleanup_services cleanup_worktree].freeze

  def perform
    job_started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    claimed_threshold = CLAIMED_TIMEOUT.ago
    paused_threshold = PAUSED_TIMEOUT.ago
    resolved = 0
    unclaimed = 0
    requeued = 0
    reactivated = 0
    skipped = 0
    recovered_orphans = 0

    cleaned_workflow_candidates.each do |agent_run|
      resolved += 1 if reconcile_failed_workflow(agent_run)
    rescue => e
      Rails.logger.warn(message: "stale_run_detector.workflow_observation_failed",
        agent_run_id: agent_run.id, error_class: e.class.name)
    end

    stale_running_runs.find_each do |agent_run|
      resolved += 1 if resolve_stale_run(agent_run)
    rescue => e
      Rails.logger.error(
        message: "stale_run_detector.resolve_failed",
        agent_run_id: agent_run.id,
        error: e.message
      )
    end

    stale_claimed_runs(claimed_threshold).find_each do |agent_run|
      case unclaim_stale_claimed_run(agent_run)
      when :unclaimed
        unclaimed += 1
      when :exhausted
        resolved += 1 if resolve_stale_run(agent_run)
      when :skip
        skipped += 1
      end
    rescue => e
      Rails.logger.error(
        message: "stale_run_detector.resolve_failed",
        agent_run_id: agent_run.id,
        error: e.message
      )
    end

    stale_native_dispatches(claimed_threshold).find_each do |agent_run|
      case TechnicalPrerequisites::ExecutionAdmission.recover_stale_dispatch(agent_run:, before: claimed_threshold)
      when :requeued
        unclaimed += 1
      when :exhausted
        resolved += 1
      end
    rescue => e
      Rails.logger.error(message: "stale_run_detector.native_dispatch_recovery_failed",
        agent_run_id: agent_run.id, error: e.message)
    end

    stale_paused_runs(paused_threshold).find_each do |agent_run|
      case requeue_stale_paused_run(agent_run)
      when :requeued
        requeued += 1
      when :exhausted
        resolved += 1 if resolve_stale_run(agent_run)
      when :skip
        skipped += 1
      end
    rescue => e
      Rails.logger.error(
        message: "stale_run_detector.resolve_failed",
        agent_run_id: agent_run.id,
        error: e.message
      )
    end

    rate_limited_due_runs.find_each do |agent_run|
      case recover_rate_limited_run(agent_run)
      when :reactivated
        reactivated += 1
      when :exhausted
        resolved += 1
      end
    rescue => e
      Rails.logger.error(
        message: "stale_run_detector.resolve_failed",
        agent_run_id: agent_run.id,
        error: e.message
      )
    end

    recovered_orphans = recover_orphaned_in_progress_issues

    duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - job_started_at) * 1000).round
    Rails.logger.info(
      message: "stale_run_detector.completed",
      resolved: resolved,
      unclaimed: unclaimed,
      requeued: requeued,
      reactivated: reactivated,
      skipped: skipped,
      recovered_orphans: recovered_orphans,
      duration_ms: duration_ms
    )

    ProcessRunQueueJob.perform_later if resolved > 0 || unclaimed > 0 || requeued > 0 || reactivated > 0 || recovered_orphans > 0
  end

  private

  # @spec TEMPORAL-ORCHESTRATION-032
  def cleaned_workflow_candidates
    candidates = AgentRun.running
      .where.not(temporal_workflow_id: [ nil, "", AgentRun::CLAIMED_SENTINEL ])
      .where.not(id: AgentRun.awaiting_completion_verification.select(:id))
      .where(container_id: nil, runner_handle: nil)
      .where("COALESCE(service_container_ids, '[]'::jsonb) = '[]'::jsonb")
      .where.not(id: Worktree.where.not(agent_run_id: nil).where.not(status: "cleaned").select(:agent_run_id))
      .where(<<~SQL.squish)
        COALESCE(worktree_path, '') = '' OR EXISTS (
          SELECT 1 FROM worktrees WHERE worktrees.agent_run_id = agent_runs.id
          AND worktrees.status = 'cleaned' AND worktrees.path = agent_runs.worktree_path)
      SQL
    TERMINAL_CLEANUP_PHASES.each do |key|
      candidates = candidates.where(<<~SQL.squish, key)
        (SELECT status FROM agent_run_phases
         WHERE agent_run_id = agent_runs.id AND phase_key = ?
         ORDER BY started_at DESC, id DESC LIMIT 1) = 'completed'
      SQL
    end
    candidates.order(:id).limit(FAILED_WORKFLOW_CHECK_LIMIT)
  end

  def reconcile_failed_workflow(agent_run)
    return false unless terminal_cleanup_complete?(agent_run)

    identity = [ agent_run.temporal_workflow_id, agent_run.temporal_run_id ]
    description = Paid.temporal_client.workflow_handle(identity.first, run_id: identity.last)
      .describe(rpc_options: Temporalio::Client::RPCOptions.new(timeout: 5, override_retry: false))
    return false unless description.status == Temporalio::Client::WorkflowExecutionStatus::FAILED

    resolve_stale_run(agent_run, failed_workflow_identity: identity)
  end

  def terminal_cleanup_complete?(agent_run)
    return false unless agent_run.status == "running"
    return false if agent_run.external_metadata[AgentRun::COMPLETION_VERIFICATION_WITHHELD_METADATA_KEY]
    return false if agent_run.container_id.present? || agent_run.runner_handle.present? || agent_run.service_container_ids.present?
    worktrees = Worktree.where(agent_run_id: agent_run.id)
    return false if worktrees.where.not(status: "cleaned").exists?
    return false if agent_run.worktree_path.present? && !worktrees.where(path: agent_run.worktree_path, status: "cleaned").exists?

    TERMINAL_CLEANUP_PHASES.all? do |key|
      agent_run.agent_run_phases.where(phase_key: key).reorder(started_at: :desc, id: :desc).pick(:status) == "completed"
    end
  end

  # Finds issues stuck in paid_state=in_progress that have no active agent
  # run. This can happen when a Temporal workflow crashes before reaching a
  # terminal activity, or when an agent run is deleted without updating the
  # associated issue. Without recovery these issues are invisible to auto-pick
  # (which skips in_progress) and invisible to all other cleanup jobs (which
  # operate top-down from AgentRun records).
  def recover_orphaned_in_progress_issues
    active_issue_ids = AgentRun.where(status: AgentRun::UNFINISHED_STATUSES)
      .where.not(issue_id: nil)
      .select(:issue_id)

    # Issues with a rate-limited run awaiting in-place re-queue are NOT orphaned:
    # recover_rate_limited_run reactivates them once their recovery window
    # elapses. rate_limited is not in UNFINISHED_STATUSES, so without this guard
    # an issue whose run is waiting out a multi-minute circuit-breaker window
    # would be reset to "new" here and auto-pick would mint a duplicate,
    # superseding run — the churn this change exists to prevent.
    awaiting_recovery_issue_ids = AgentRun.rate_limited
      .where.not(rate_limited_until: nil)
      .where.not(issue_id: nil)
      .select(:issue_id)

    count = 0

    Issue.where(paid_state: "in_progress")
      .where.not(id: active_issue_ids)
      .where.not(id: awaiting_recovery_issue_ids)
      .where("updated_at < ?", ORPHANED_IN_PROGRESS_AGE.ago)
      .find_each do |issue|
      issue.with_lock do
        issue.reload
        next unless recoverable_orphaned_issue?(issue)

        target_state = issue.is_pull_request? ? "completed" : "new"
        issue.update!(paid_state: target_state)
        count += 1
        Rails.logger.info(
          message: "stale_run_detector.recovered_orphaned_in_progress",
          issue_id: issue.id,
          issue_number: issue.github_number,
          project_id: issue.project_id,
          is_pull_request: issue.is_pull_request?,
          new_paid_state: target_state
        )
      end
    rescue => e
      Rails.logger.error(
        message: "stale_run_detector.recover_orphan_failed",
        issue_id: issue.id,
        error: e.message
      )
    end
    count
  end

  def recoverable_orphaned_issue?(issue)
    return false unless issue.paid_state == "in_progress"
    return false if AgentRun.where(issue: issue, status: AgentRun::UNFINISHED_STATUSES).exists?
    # A rate-limited run with a recovery time is awaiting in-place re-queue, not
    # orphaned (defends against a sibling becoming due between the query and the
    # locked re-check).
    return false if AgentRun.rate_limited.where(issue: issue).where.not(rate_limited_until: nil).exists?
    return false if orphaned_enhance_issue_recheck?(issue)

    true
  end

  # FetchIssuesActivity intentionally moves a needs_input issue to
  # in_progress before QueueAgentRunActivity persists the follow-up
  # enhance_issue run. If that workflow dies in between, the issue is
  # orphaned but still semantically belongs to the enhance_issue path.
  # Resetting it to "new" would let normal auto-pick queue create_pr
  # instead of the intended enhancement rerun.
  #
  # Note: QueueAgentRunActivity is the only place that increments
  # +enhance_issue_rounds+ in the current flow, so the post-recheck but
  # pre-QueueAgentRunActivity crash window still has rounds == 0. The
  # +latest_goal_for+ check covers that window — the only way the issue
  # could be in_progress with no active run AND not yet labeled needs_input
  # or enhanced is if a previous enhance_issue run drove the transition.
  # A fresh create_pr/analyze_issue orphan has a non-enhance latest goal
  # and is reset normally.
  # @spec ISSUE-ENHANCEMENT-011
  def orphaned_enhance_issue_recheck?(issue)
    return false if issue.has_label?(issue.project.enhance_issue_needs_input_label_name)
    return false if issue.has_label?(issue.project.enhance_issue_enhanced_label_name)

    latest_goal_for(issue) == "enhance_issue"
  end

  def latest_goal_for(issue)
    issue.agent_runs.order(created_at: :desc, id: :desc).limit(1).pick(:goal)
  end

  # Runs stuck in "running" whose age exceeds the adaptive stale cutoff for
  # their goal. Individual run timeouts are enforced by Temporal; this job is
  # a safety net for orphaned runs where the workflow died.
  def stale_running_runs
    AgentRun.stale_running
  end

  # Claimed runs whose last update was before the threshold. This includes
  # legacy queued+claimed rows and admitted running rows that have not set
  # started_at yet, because both states represent work claimed by Temporal
  # that never reached real agent execution.
  def stale_claimed_runs(threshold)
    AgentRun.stale_claimed.where("updated_at < ?", threshold)
  end

  # Native dispatches have no Temporal claim; the execution job consumes their token.
  # @spec PARTIAL-CLOSEOUT-067
  def stale_native_dispatches(threshold)
    AgentRun.running.where(synthetic: true, started_at: nil, temporal_workflow_id: nil)
      .where(goal: [ AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL, AgentRun::CLOSEOUT_VERIFICATION_GOAL ])
      .where("provisioning_started_at < ?", threshold)
      .where("external_metadata -> 'native_queue_dispatch' ->> 'state' = ?", "queued")
  end

  # Runs stuck in "paused" whose pause timestamp is before the threshold.
  # A create_feature run awaiting clarification is intentionally paused and is
  # resumed only by the answer flow, not stale recovery.
  # @spec TEMPORAL-ORCHESTRATION-006
  def stale_paused_runs(threshold)
    AgentRun.paused
      .where("paused_at < ?", threshold)
      .where("external_metadata ->> ? IS NULL", AgentRuns::AdmissionInbox::PAUSE_KEY)
      .where.not(id: AgentRun.awaiting_human_clarification.select(:id))
  end

  # Runs parked in "rate_limited" (runner unavailable / transient infra) whose
  # recovery window has elapsed. Nothing else re-queues these, so without this
  # pass "rate_limited" is effectively terminal.
  def rate_limited_due_runs
    AgentRun.rate_limited_due
  end

  # True when another unfinished run holds this run's execution identity.
  # Ordinary goals mirror the active issue/PR indexes. Native closeout
  # verification is deliberately excluded from those indexes because each
  # reviewed criterion has its own admission identity.
  # @spec PARTIAL-CLOSEOUT-067
  def active_sibling_exists?(agent_run)
    return active_native_closeout_sibling_exists?(agent_run) if agent_run.native_closeout_verification?

    scope = AgentRun.where(project_id: agent_run.project_id, goal: agent_run.goal,
      status: AgentRun::UNFINISHED_STATUSES).where.not(id: agent_run.id)
    return true if agent_run.issue_id && scope.where(issue_id: agent_run.issue_id).exists?
    return true if agent_run.source_pull_request_number &&
      scope.where(source_pull_request_number: agent_run.source_pull_request_number).exists?

    false
  end

  def active_native_closeout_sibling_exists?(agent_run)
    AgentRun.where(project_id: agent_run.project_id, issue_id: agent_run.issue_id,
      goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL,
      source_pull_request_number: agent_run.source_pull_request_number,
      base_commit_sha: agent_run.base_commit_sha,
      closeout_mapping_id: agent_run.closeout_mapping_id,
      closeout_criterion_key: agent_run.closeout_criterion_key,
      closeout_recipe_version: agent_run.closeout_recipe_version,
      closeout_recipe_digest: agent_run.closeout_recipe_digest,
      closeout_target_revision: agent_run.closeout_target_revision,
      closeout_verification_generation: agent_run.closeout_verification_generation,
      status: AgentRun::UNFINISHED_STATUSES).where.not(id: agent_run.id).exists?
  end

  # Re-queues a rate-limited run whose recovery window has passed, in place,
  # without minting a new run (the existing run keeps the issue's active-run
  # slot, so no superseding duplicate is created). The run has no live workflow
  # or container at this point, so no cancellation/cleanup is required.
  #
  # Returns :reactivated when re-queued, :exhausted when the requeue budget is
  # spent (left terminally failed so the problem surfaces), or :skip otherwise.
  def recover_rate_limited_run(agent_run)
    agent_run.with_lock do
      agent_run.reload
      return :skip unless agent_run.status == "rate_limited"
      return :skip if agent_run.rate_limited_until.blank? || agent_run.rate_limited_until > Time.current
      if agent_run.native_closeout_verification? && native_recovery_owns_resources?(agent_run)
        if record_native_recovery_ownership_disposition(agent_run)
          agent_run.log!("system", "Native closeout recovery requires ownership reconciliation")
        end
        log_skip(agent_run, "native_recovery_requires_ownership_reconciliation")
        return :skip
      end

      capacity_parked = capacity_parked_run?(agent_run)

      if !capacity_parked && agent_run.stale_requeue_count >= AgentRun::MAX_RATE_LIMITED_REQUEUES
        agent_run.update!(
          status: "failed",
          completed_at: Time.current,
          error_message: "Runner unavailable: retry limit reached (#{AgentRun::MAX_RATE_LIMITED_REQUEUES}); #{agent_run.error_message}".truncate(500),
          duration_seconds: agent_run.duration
        )
        agent_run.log!("system",
          "Rate-limited run retry limit reached (#{AgentRun::MAX_RATE_LIMITED_REQUEUES}), staying failed")
        update_issue_state_after_terminal_recovery(agent_run)
        Rails.logger.warn(
          message: "stale_run_detector.rate_limited_exhausted",
          agent_run_id: agent_run.id,
          project_id: agent_run.project_id,
          stale_requeue_count: agent_run.stale_requeue_count
        )
        return :exhausted
      end

      # A genuine duplicate retains the active work's identity. Distinct native
      # closeout criteria do not share the ordinary coding issue/PR slots.
      if active_sibling_exists?(agent_run)
        agent_run.update!(
          status: "failed",
          completed_at: Time.current,
          error_message: recovery_supersession_message(agent_run).truncate(500),
          duration_seconds: agent_run.duration
        )
        log_skip(agent_run, recovery_supersession_disposition(agent_run))
        return :skip
      end

      agent_run.update!(
        status: "queued",
        queue_entered_at: Time.current,
        stale_requeue_count: capacity_parked ? agent_run.stale_requeue_count : agent_run.stale_requeue_count + 1,
        stale_skip_count: 0,
        started_at: nil,
        completed_at: nil,
        duration_seconds: nil,
        rate_limited_until: nil,
        temporal_workflow_id: nil,
        temporal_run_id: nil,
        service_environment: nil,
        container_id: nil,
        service_container_ids: [],
        external_metadata: agent_run.external_metadata.except("capacity_park_reason")
      )
      agent_run.log!("system",
        if capacity_parked
          "Capacity-parked run re-queued by stale run detector"
        else
          "Rate-limited run re-queued by stale run detector " \
          "(attempt #{agent_run.stale_requeue_count}/#{AgentRun::MAX_RATE_LIMITED_REQUEUES})"
        end)
      Rails.logger.info(
        message: "stale_run_detector.reactivated_rate_limited_run",
        agent_run_id: agent_run.id,
        project_id: agent_run.project_id,
        stale_requeue_count: agent_run.stale_requeue_count,
        capacity_parked: capacity_parked
      )
      :reactivated
    end
  end

  def capacity_parked_run?(agent_run)
    agent_run.external_metadata["capacity_park_reason"].present?
  end

  def native_recovery_owns_resources?(agent_run)
    agent_run.started_at.present? || agent_run.provisioning_started_at.present? ||
      agent_run.container_id.present? || agent_run.service_container_ids.present? ||
      agent_run.service_environment.present? || agent_run.temporal_workflow_id.present? ||
      agent_run.external_metadata.dig(TechnicalPrerequisites::ExecutionAdmission::DISPATCH_KEY).present?
  end

  def record_native_recovery_ownership_disposition(agent_run)
    recovery = agent_run.reconciliation.to_h.fetch("capacity_recovery", {})
    return false if recovery["disposition"] == "ownership_reconciliation_required"

    agent_run.update!(reconciliation: agent_run.reconciliation.merge(
      "capacity_recovery" => recovery.merge("disposition" => "ownership_reconciliation_required")
    ))
  end

  def recovery_supersession_message(agent_run)
    return "Native closeout recovery blocked by an active run with the same criterion identity" if agent_run.native_closeout_verification?

    "Superseded by another active run during recovery"
  end

  def recovery_supersession_disposition(agent_run)
    return "active_native_closeout_criterion_identity" if agent_run.native_closeout_verification?

    "active_sibling_exists"
  end

  # Attempts to unclaim a stale claimed queued run.
  # Returns :unclaimed if successfully unclaimed, :exhausted if requeue/skip budget
  # is spent (caller should time out), or :skip if the run should be retried later.
  #
  # If a Temporal workflow was already started for this run (temporal_workflow_id
  # is a real workflow ID, not just "claimed"), we cancel it *before* unclaiming
  # so ProcessRunQueueJob can start a fresh workflow without racing the old one.
  # If cancellation fails with a non-NOT_FOUND error, we skip the unclaim to
  # avoid duplicate workflows — the next detector cycle will retry.
  def unclaim_stale_claimed_run(agent_run)
    result = requeue_stale_unfinished_run(agent_run, claimed_requeue_policy)
    result == :requeued ? :unclaimed : result
  end

  def requeue_stale_paused_run(agent_run)
    requeue_stale_unfinished_run(agent_run, paused_requeue_policy)
  end

  def requeue_stale_unfinished_run(agent_run, policy)
    old_resources = {}

    agent_run.with_lock do
      agent_run.reload
      return skip_requeue(agent_run, "finished") if agent_run.finished?
      return skip_requeue(agent_run, "status_changed") unless policy.fetch(:statuses).include?(agent_run.status)
      if agent_run.paused? && agent_run.external_metadata[AgentRuns::AdmissionInbox::PAUSE_KEY].present?
        return skip_requeue(agent_run, "awaiting_admission_resume")
      end
      if policy[:claimed]
        return skip_requeue(agent_run, "no_longer_claimed") unless agent_run.temporal_workflow_id.present?
      end
      return skip_requeue(agent_run, "not_stale") unless stale_for_requeue?(agent_run, policy)
      return :exhausted if timeout_before_requeue?(agent_run, policy)
      return :exhausted if agent_run.stale_requeue_count >= MAX_STALE_REQUEUES

      old_resources = captured_resources(agent_run)

      unless cancel_temporal_workflow(agent_run, agent_run.temporal_workflow_id)
        return skip_after_cancel_failure(agent_run)
      end

      agent_run.update!(requeue_attributes(agent_run, policy))
      agent_run.log!("system", stale_requeue_log(agent_run))

      Rails.logger.info(
        message: "stale_run_detector.#{policy[:log_action]}_stale_#{agent_run.status_before_last_save}_run",
        agent_run_id: agent_run.id,
        project_id: agent_run.project_id,
        stale_requeue_count: agent_run.stale_requeue_count
      )
    end

    cleanup_docker_resources_by_id(agent_run, old_resources)

    :requeued
  end

  def captured_resources(agent_run)
    {
      container_id: agent_run.container_id,
      service_container_ids: agent_run.service_container_ids.dup,
      service_environment: agent_run.service_environment&.dup,
      stale_requeue_count: agent_run.stale_requeue_count
    }
  end

  def claimed_requeue_policy
    {
      statuses: %w[queued running],
      stale_attribute: :updated_at,
      threshold: CLAIMED_TIMEOUT.ago,
      reset_attributes: {
        started_at: nil,
        completed_at: nil,
        duration_seconds: nil
      },
      claimed: true,
      log_action: "unclaimed"
    }
  end

  def paused_requeue_policy
    {
      statuses: [ "paused" ],
      stale_attribute: :paused_at,
      threshold: PAUSED_TIMEOUT.ago,
      reset_attributes: {
        started_at: nil,
        completed_at: nil,
        duration_seconds: nil,
        paused_at: nil,
        guardrail_violation_type: nil,
        guardrail_context: nil
      },
      timeout_before_requeue: true,
      log_action: "requeued"
    }
  end

  def stale_for_requeue?(agent_run, policy)
    stale_at = agent_run.public_send(policy.fetch(:stale_attribute))
    stale_at.present? && stale_at < policy.fetch(:threshold)
  end

  def timeout_before_requeue?(agent_run, policy)
    policy[:timeout_before_requeue] && non_restartable_paused_run?(agent_run)
  end

  def non_restartable_paused_run?(agent_run)
    guardrail_violation_type(agent_run) == "time_limit" && agent_run.iterations.to_i.zero?
  end

  def guardrail_violation_type(agent_run)
    agent_run.guardrail_violation_type.presence ||
      agent_run.guardrail_context&.dig("violation_type").presence
  end

  def requeue_attributes(agent_run, policy)
    {
      status: "queued",
      queue_entered_at: Time.current,
      stale_requeue_count: agent_run.stale_requeue_count + 1,
      stale_skip_count: 0,
      temporal_workflow_id: nil,
      temporal_run_id: nil,
      service_environment: nil,
      container_id: nil,
      service_container_ids: []
    }.merge(policy.fetch(:reset_attributes))
  end

  def stale_requeue_log(agent_run)
    previous_status = agent_run.status_before_last_save
    if previous_status == "queued"
      "Stale claimed queued run unclaimed by stale run detector (attempt #{agent_run.stale_requeue_count}/#{MAX_STALE_REQUEUES})"
    else
      "Stale #{previous_status} run requeued by stale run detector (attempt #{agent_run.stale_requeue_count}/#{MAX_STALE_REQUEUES})"
    end
  end

  def skip_after_cancel_failure(agent_run)
    agent_run.increment!(:stale_skip_count)
    log_skip(agent_run, "temporal_cancel_failed")

    return :exhausted if agent_run.stale_skip_count >= MAX_STALE_SKIPS

    :skip
  end

  def skip_requeue(agent_run, reason)
    log_skip(agent_run, reason)
    :skip
  end

  def log_skip(agent_run, reason)
    Rails.logger.warn(
      message: "stale_run_detector.skipped_stale_run",
      agent_run_id: agent_run.id,
      project_id: agent_run.project_id,
      status: agent_run.status,
      reason: reason,
      stale_requeue_count: agent_run.stale_requeue_count,
      stale_skip_count: agent_run.stale_skip_count
    )
  end

  def resolve_stale_run(agent_run, failed_workflow_identity: nil)
    old_resources = {}

    agent_run.with_lock do
      agent_run.reload
      return false if agent_run.finished?
      if failed_workflow_identity
        return false unless [ agent_run.temporal_workflow_id, agent_run.temporal_run_id ] == failed_workflow_identity
        return false unless terminal_cleanup_complete?(agent_run)
      end

      old_resources = captured_resources(agent_run)

      agent_run.update!(
        status: failed_workflow_identity ? "failed" : "timeout",
        completed_at: Time.current,
        error_message: failed_workflow_identity ? "Temporal workflow failed after verified cleanup" :
          "#{AgentRun::STALE_DETECTOR_ERROR_PREFIX}: stuck in '#{agent_run.status}' beyond timeout threshold",
        duration_seconds: agent_run.duration
      )
      agent_run.log!("system", failed_workflow_identity ? "Failed workflow reconciled after cleanup" :
        "Run marked as timed out by stale run detector")

      unless failed_workflow_identity && agent_run.issue&.paid_state == "manual_review"
        update_issue_state_after_terminal_recovery(agent_run)
      end

      Rails.logger.warn(
        message: "stale_run_detector.resolved_stale_run",
        agent_run_id: agent_run.id,
        project_id: agent_run.project_id,
        previous_status: agent_run.status_before_last_save,
        started_at: agent_run.started_at,
        created_at: agent_run.created_at
      )
    end

    cleanup_docker_resources_by_id(agent_run, old_resources) unless failed_workflow_identity

    true
  end

  # A clarification round's run-owned identity survives unrelated issue-state
  # writes. Preserve its answer flow whenever its externally visible label and
  # locally stored questions still agree that human input is pending.
  # @spec TEMPORAL-ORCHESTRATION-008
  def update_issue_state_after_terminal_recovery(agent_run)
    issue = agent_run.issue
    return unless issue
    # A report-only validation never authorizes implementation, so recovering
    # it must not rewrite the issue's paid state.
    # @spec PARTIAL-CLOSEOUT-032
    return if agent_run.technical_prerequisite_validation_goal?

    target_state = if active_clarification_gate?(agent_run, issue)
      "needs_input"
    elsif agent_run.review_goal?
      "completed"
    else
      "failed"
    end
    issue.update!(paid_state: target_state) unless issue.paid_state == target_state
  end

  def active_clarification_gate?(agent_run, issue)
    agent_run.feature_clarification_round_recorded? &&
      issue.has_label?(issue.project.enhance_issue_needs_input_label_name) &&
      issue.needs_input_questions.present?
  end

  # Cancels a Temporal workflow by its captured workflow_id. Returns true if
  # the workflow was successfully cancelled or was not found (already completed).
  # Returns false if cancellation failed for another reason, signaling that
  # the caller should not proceed with requeuing to avoid duplicate workflows.
  def cancel_temporal_workflow(agent_run, workflow_id)
    return true if workflow_id.blank?
    return true if workflow_id == AgentRun::CLAIMED_SENTINEL

    handle = Paid.temporal_client.workflow_handle(workflow_id)
    handle.cancel
    true
  rescue Temporalio::Error::RPCError => e
    raise unless e.code == Temporalio::Error::RPCError::Code::NOT_FOUND

    Rails.logger.info(
      message: "stale_run_detector.cancel_workflow_not_found",
      agent_run_id: agent_run.id,
      temporal_workflow_id: workflow_id
    )
    true
  rescue => e
    Rails.logger.warn(
      message: "stale_run_detector.cancel_workflow_failed",
      agent_run_id: agent_run.id,
      temporal_workflow_id: workflow_id,
      error_class: e.class.name,
      error: e.message
    )
    false
  end

  # Cleans up docker resources using IDs captured under the row lock.
  # Reconnects to the container by old_container_id directly (rather
  # than going through agent_run.cleanup_container) so we never read a
  # potentially-changed container_id from the DB. Uses a conditional update
  # (WHERE container_id = old_id) to avoid clobbering a new container_id
  # if the run was re-provisioned after the lock was released.
  #
  # Service containers are cleaned up using the captured old_service_container_ids
  # rather than reading from agent_run, which may have been cleared under the lock.
  def cleanup_docker_resources_by_id(agent_run, old_resources = {})
    old_container_id = old_resources[:container_id]

    if old_container_id.present?
      begin
        service = Containers::Provision.reconnect(
          agent_run: agent_run,
          container_id: old_container_id,
          worktree_path: agent_run.worktree_path
        )
        service.cleanup(force: true)
      rescue => e
        Rails.logger.warn(
          message: "stale_run_detector.container_cleanup_failed",
          agent_run_id: agent_run.id,
          error_class: e.class.name,
          error: e.message
        )
      end
      # Only clear container_id if it hasn't changed since we captured it
      AgentRun.where(id: agent_run.id, container_id: old_container_id)
              .update_all(container_id: nil)
    end

    cleanup_service_containers(agent_run, old_resources)
  end

  # Cleans up service containers using IDs captured under the row lock.
  # Assigns the captured state back onto the in-memory agent_run so
  # ServiceProvisioner#cleanup can read the exact services and database name
  # provisioned for the old attempt (the DB record was already cleared inside
  # the lock). The provisioner clears only the service_container_ids column
  # so the restored service_environment is not persisted back to the DB.
  def cleanup_service_containers(agent_run, old_resources)
    begin
      service_container_ids = old_resources[:service_container_ids]
      service_environment = old_resources[:service_environment]

      # Restore captured IDs in memory so the provisioner can read them;
      # the DB record was already cleared inside the lock.
      agent_run.service_container_ids = service_container_ids if service_container_ids.present?
      agent_run.service_environment = service_environment if service_environment.present?
      Containers::ServiceProvisioner.new.cleanup(agent_run,
        stale_requeue_count: old_resources[:stale_requeue_count])
    rescue => e
      Rails.logger.warn(
        message: "stale_run_detector.service_cleanup_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message
      )
    end
  end
end
