# frozen_string_literal: true

module Paid
  module GoodJobConfig
    DEFAULT_QUEUES = "default:3;maintenance:2;metrics:2;knowledge:3;low_priority:1;shadow_evaluation:1"

    module_function

    def execution_mode(env = ENV)
      env.fetch("GOOD_JOB_EXECUTION_MODE", :async_server).to_sym
    end

    def max_threads(env = ENV)
      resolve_from_db("good_job_max_threads", env_key: "GOOD_JOB_MAX_THREADS", env: env, default: 12)
    end

    # A tenant may persist its own queue allocation, which wins over the
    # environment. Reconciliation keeps the platform-required queues served and
    # the per-queue threads inside the pool budget.
    # @spec INTENT-CONFORMANCE-ROLLOUT-011
    def queues(env = ENV)
      WorkerSettings::GoodJobQueues.reconcile(
        resolve_from_db("good_job_queues", env_key: "GOOD_JOB_QUEUES", env: env, default: DEFAULT_QUEUES),
        max_threads: max_threads(env)
      )
    end

    def resolve_from_db(key, env_key:, env:, default:)
      TenantSetting.resolve_worker_setting(key, env_key: env_key, env: env, default: default)
    rescue NameError
      resolve_from_env(env_key, env:, default:)
    rescue ActiveRecord::ConnectionNotEstablished, ActiveRecord::NoDatabaseError, ActiveRecord::StatementInvalid, ArgumentError
      default
    end

    def resolve_from_env(env_key, env:, default:)
      fallback = env.fetch(env_key, nil)
      return default unless fallback
      begin
        Integer(fallback)
      rescue ArgumentError
        fallback
      end
    end

    def poll_interval(env = ENV)
      Integer(env.fetch("GOOD_JOB_POLL_INTERVAL", "3"))
    end

    def shutdown_timeout(env = ENV)
      Integer(env.fetch("GOOD_JOB_SHUTDOWN_TIMEOUT", "25"))
    end

    def enable_cron(env = ENV)
      ActiveModel::Type::Boolean.new.cast(env.fetch("GOOD_JOB_ENABLE_CRON", "true"))
    end

    def bootstrap_startup_jobs?(env = ENV, server_process: defined?(Rails::Server))
      server_process || bootstrap_on_start?(env)
    end

    def bootstrap_on_start?(env = ENV)
      ActiveModel::Type::Boolean.new.cast(env.fetch("GOOD_JOB_BOOTSTRAP_ON_START", "false"))
    end
  end
end

# @spec RAILS-CONTROL-PLANE-003
# @spec TEMPORAL-ORCHESTRATION-003
# Configure GoodJob worker pools, queue roles, and cron schedule.
#
# Queue priority order (highest to lowest):
#   1. default     — core business logic (run queue processing, workflow health, etc.)
#   2. maintenance — cleanup, reconciliation, recovery (can tolerate brief delays)
#   3. metrics     — telemetry and analytics (deferrable under load)
#   4. knowledge   — embedding and indexing (CPU-intensive, bursty)
#   5. low_priority — dashboard broadcasts, delayed feedback, non-urgent batch work
#   6. shadow_evaluation — long-running, provider-bound reviewer evaluations
#
# Thread allocation (default total: 12 threads):
#   - default:3     — reserves 3 threads for critical work
#   - maintenance:2  — 2 threads for cleanup/reconciliation
#   - metrics:2      — 2 threads for telemetry collection
#   - knowledge:3    — 3 threads for collection and embedding (CPU-bound, bursty)
#   - low_priority:1 — 1 thread for non-urgent work
#   - shadow_evaluation:1 — isolates long-running reviewer evaluations
#
# See docs/WORKER_POOL_TUNING.md for deployment sizing guidance.
Rails.application.configure do
  config.good_job.execution_mode = Paid::GoodJobConfig.execution_mode

  config.good_job.cleanup_preserved_jobs_before_seconds_ago = 1.day
  # Cron scheduling is safe to enable on multiple hosts: GoodJob 4.x stamps
  # every cron enqueue with a (cron_key, cron_at) pair guarded by the unique
  # index `index_good_jobs_on_cron_key_and_cron_at_cond`, so a duplicate tick
  # from a second host enqueues nothing. GOOD_JOB_ENABLE_CRON=false remains an
  # available optimization for hosts that should skip scheduler polling
  # entirely (see docs/SCALING.md § Horizontal Scaling).
  config.x.good_job_enable_cron = Paid::GoodJobConfig.enable_cron
  config.good_job.enable_cron = config.x.good_job_enable_cron

  # Keep frequent maintenance jobs staggered across the 5-minute window. Several
  # of these jobs scan projects, containers, queues, or external services; if
  # they all enqueue on :00/:05/:10 boundaries, the in-process async_server
  # worker can see a short memory spike large enough to OOM the Rails process.
  config.good_job.cron = {
    main_ci_recovery: { cron: "* * * * *", class: "MainCiSweepJob" },
    worktree_cleanup: {
      cron: "0 */6 * * *",
      class: "WorktreeOrphanCleanupJob"
    },
    poll_workflow_health_check: {
      cron: "1-59/5 * * * *",
      class: "PollWorkflowHealthCheckJob"
    },
    reconcile_image_executions: {
      cron: "1-59/5 * * * *",
      class: "ReconcileImageExecutionsJob",
      queue: "maintenance",
      description: "Reconcile expired scheduler-owned review image resources"
    },
    review_dependency_prewarm: {
      cron: "7-59/15 * * * *",
      class: "ReviewDependencyImages::PrewarmJob",
      queue: "maintenance",
      description: "Prepare the review dependency environment after a new base or dependency identity is adopted"
    },
    stale_run_detector: {
      cron: "2-59/5 * * * *",
      class: "StaleRunDetectorJob"
    },
    docker_orphan_cleanup: {
      cron: "3-59/5 * * * *",
      class: "DockerOrphanCleanupJob",
      description: "Remove orphaned Docker containers and volumes"
    },
    recover_missing_pull_request_labels: {
      cron: "0 * * * *",
      class: "RecoverMissingPullRequestLabelsJob",
      description: "Re-apply paid-generated labels to Paid-created pull requests"
    },
    models_sync: {
      cron: "0 0 * * *",
      class: "ModelsSyncJob",
      description: "Seed/update LlmModel records from known models list"
    },
    free_models_sync: {
      cron: "15 0 * * *",
      class: "FreeModels::SyncJob",
      queue: "maintenance",
      description: "Sync OpenRouter free models into the LlmModel catalog"
    },
    openrouter_zdr_sync: {
      cron: "30 0 * * *",
      class: "OpenrouterZdr::SyncJob",
      queue: "maintenance",
      description: "Sync OpenRouter advertised ZDR endpoint eligibility"
    },
    model_health_check: {
      cron: "0 5 * * *",
      class: "ModelHealthCheckJob",
      queue: "maintenance",
      description: "Detect provider model catalog drift and broken runner models; file a self-repo issue"
    },
    account_health_check_sweep: {
      cron: "30 5 * * *",
      class: "AccountHealthCheckSweepJob",
      queue: "maintenance",
      description: "Daily sweep recomputing project configuration health checks and refreshing the cached results"
    },
    project_dashboard_metrics_sweep: {
      cron: "45 0 * * *",
      class: "ProjectDashboardMetricsSweepJob",
      queue: "maintenance",
      description: "Daily refresh of project dashboard metric snapshots"
    },
    legacy_partial_closeout_reconciliation_sweep: {
      cron: "45 5 * * *",
      class: "LegacyPartialCloseoutReconciliationSweepJob",
      queue: "maintenance",
      description: "Daily bounded reconciliation of legacy partial closeouts"
    },
    closeout_verification_reconciliation_sweep: {
      cron: "50 5 * * *",
      class: "CloseoutVerificationReconciliationSweepJob",
      queue: "maintenance",
      description: "Daily bounded admission recovery for observed merged pull requests"
    },
    live_target_closeout_verification_sweep: {
      cron: "*/5 * * * *",
      class: "LiveTargetCloseoutVerificationSweepJob",
      queue: "maintenance",
      description: "Bounded observation and admission recovery for confirmed live environment targets"
    },
    closeout_verification_retry_sweep: {
      cron: "*/5 * * * *",
      class: "CloseoutVerificationRetrySweepJob",
      queue: "maintenance",
      description: "Bounded recovery of reviewed closeout verification retry generations"
    },
    technical_prerequisite_validation_sweep: {
      cron: "*/5 * * * *",
      class: "TechnicalPrerequisiteValidationSweepJob",
      queue: "maintenance",
      description: "Reobserve queued prerequisite validations waiting for shared execution capacity"
    },
    partial_closeout_projection_reconciliation_sweep: {
      cron: "6-59/15 * * * *",
      class: "PartialCloseoutProjectionReconciliationSweepJob",
      queue: "maintenance",
      description: "Recompute stale partial-closeout Inbox projections after missed event triggers"
    },
    design_artifact_reconciliation_sweep: {
      cron: "0 6 * * *",
      class: "FeatureIntents::DesignArtifactReconciliationSweepJob",
      queue: "maintenance",
      description: "Daily bounded reconciliation of open design pull requests against issue trees"
    },
    ab_test_analysis: {
      cron: "0 */4 * * *",
      class: "AbTestAnalysisCheckJob",
      description: "Check running A/B tests for auto-completion"
    },
    process_run_queue: {
      cron: "*/5 * * * *",
      class: "ProcessRunQueueJob",
      description: "Process queued agent runs"
    },
    linear_ticket_sync: {
      cron: "*/5 * * * *",
      class: "LinearTicketSyncJob",
      description: "Synchronize due Linear ticket connections"
    },
    auto_pick_queue_backfill: {
      cron: "0 * * * *",
      class: "AutoPickQueueBackfillJob",
      description: "Backfill eager auto-pick queue seeding for already-enabled projects"
    },
    auto_pick_eligibility_sweep: {
      cron: "7-59/15 * * * *",
      class: "AutoPickEligibilitySweepJob",
      description: "Periodic re-evaluation of all open issues for auto-pick eligibility"
    },
    dependency_cycle_reconciliation: {
      cron: "11-59/30 * * * *",
      class: "DependencyCycleReconciliationJob",
      description: "Reconcile persisted effective dependency cycles"
    },
    partial_closeout_acceptance_audit_sweep: {
      cron: "11-59/15 * * * *",
      class: "PartialCloseoutAcceptanceAuditSweepJob",
      description: "Queue one report-only audit per eligible merged closeout evidence generation"
    },
    analyze_issue_followup_backfill: {
      cron: "15 * * * *",
      class: "AnalyzeIssueFollowupBackfillJob",
      description: "Backfill follow-up runs for legacy analyzed issues"
    },
    service_container_reconciliation: {
      cron: "1-59/5 * * * *",
      class: "ServiceContainerReconciliationJob",
      description: "Reconcile service container DB records against Docker state"
    },
    # Stagger onto the previously-unused 5-minute offset so the Docker-heavy
    # reconciliation job does not co-fire with container_pool_replenishment
    # and chat_idle_reaper on minute 4/9/14/... — good_job_control_concurrency_with
    # only smooths in-GoodJob overlap, not the wall-clock burst on the daemon.
    execution_resource_reconciliation: {
      cron: "5-59/5 * * * *",
      class: "ExecutionResourceReconciliationJob",
      description: "Reconcile execution resource ledger rows against runner/provider state"
    },
    apple_verification_bundle_retention_sweep: {
      cron: "1-59/5 * * * *",
      class: "AppleVerificationBundleRetentionSweepJob",
      description: "Delete expired Apple verification bundles and VMs"
    },
    container_pool_replenishment: {
      cron: "4-59/5 * * * *",
      class: "PoolReplenishmentJob",
      description: "Maintain warm agent container pool"
    },
    knowledge_audit_retention: {
      cron: "0 3 * * *",
      class: "KnowledgeAuditRetentionJob",
      description: "Delete knowledge audit events older than 90 days"
    },
    audit_event_retention: {
      cron: "0 4 * * *",
      class: "AuditEventRetentionJob",
      description: "Delete account audit events older than 365 days"
    },
    execution_audit_event_retention: {
      cron: "0 5 * * *",
      class: "ExecutionAuditEventRetentionJob",
      description: "Delete execution audit events older than 400 days"
    },
    screenshot_cleanup: {
      cron: "30 3 * * *",
      class: "ScreenshotCleanupJob",
      description: "Delete uploaded screenshots older than the retention window"
    },
    agent_combo_image_cleanup: {
      cron: "45 3 * * *",
      queue: "maintenance",
      class: "AgentComboImageCleanupJob",
      description: "Prune unreferenced paid-agent combo images past the retention window (RDR-046)"
    },
    docker_disk_cleanup: {
      cron: "17 4 * * * UTC",
      queue: "maintenance",
      class: "DockerDiskCleanupJob",
      description: "Opt-in local Docker image and build-cache cleanup with seven-day retention"
    },
    orphan_branch_reaper: {
      cron: "0 * * * *",
      class: "OrphanBranchReaperJob",
      description: "Delete remote branches orphaned by retried/timeout/failed agent runs"
    },
    prompt_evolution: {
      cron: "0 3 * * 1",
      class: "PromptEvolutionJob",
      description: "Trigger prompt evolution workflows for eligible prompts (weekly)"
    },
    style_guide_evolution: {
      cron: "30 3 * * 1",
      class: "StyleGuideEvolutionJob",
      description: "Trigger style guide evolution workflows for eligible guides (weekly)"
    },
    delayed_human_feedback: {
      # Runs hourly, but the job itself skips runs polled within the last 12 hours
      # (SWEEP_INTERVAL). Hourly ticks prevent the scenario where a poll just
      # after a 12-hour cron tick causes the next tick to defer re-polling to ~24h.
      cron: "0 * * * *",
      class: "DelayedHumanFeedbackCollectionJob",
      description: "Collect delayed human feedback (reactions, reviews) for recent agent runs"
    },
    queue_monitor: {
      cron: "2-59/5 * * * *",
      class: "QueueMonitorJob",
      description: "Monitor queue depths and alert when thresholds are exceeded"
    },
    notifications_check_runner_quotas: {
      cron: "3-59/5 * * * *",
      class: "Notifications::CheckRunnerQuotasJob",
      description: "Publish runner quota exhaustion notifications"
    },
    runner_quota_balance: {
      cron: "9-59/15 * * * *",
      class: "RunnerQuotaBalanceJob",
      description: "Recalculate automated runner weights from remaining quota"
    },
    runner_refresh_quota_snapshots: {
      cron: "12-59/15 * * * *",
      class: "Runners::RefreshQuotaSnapshotsJob",
      description: "Proactively refresh upstream quota snapshots for all runners (RDR-025a)"
    },
    llm_output_metric_feedback: {
      cron: "0 */6 * * *",
      class: "LlmOutputMetricFeedbackCollectionJob",
      description: "Collect feedback for LLM output metrics (decision records)"
    },
    github_token_health_check: {
      cron: "0 6 * * *",
      class: "GithubTokenHealthCheckJob",
      description: "Validate all active GitHub tokens and flag revoked/expired ones"
    },
    claude_auth_health_check: {
      cron: "0 */4 * * *",
      class: "ClaudeAuthHealthCheckJob",
      description: "Check Claude subscription auth health and flag expired or expiring credentials"
    },
    claude_credential_keep_warm: {
      cron: "0 */4 * * *",
      class: "ClaudeCredentialKeepWarmJob",
      description: "Refresh host-forwarded Claude subscription credentials before expiry (RDR-041 Phase 3)"
    },
    chat_idle_reaper: {
      cron: "4-59/5 * * * *",
      class: "ChatSessions::IdleReaperJob",
      description: "Close idle chat sessions past their timeout"
    },
    chat_auto_resume_rate_limited_sweep: {
      cron: "1-59/5 * * * *",
      class: "ChatSessions::AutoResumeRateLimitedSweepJob",
      description: "Resend the last message for chat sessions whose runner rate-limit pause has elapsed (#3953)"
    },
    chat_turns_stall_detector: {
      cron: "14-59/5 * * * *",
      class: "ChatTurns::StallDetectorJob",
      description: "Detect chat turns with no durable activity beyond the stall threshold and notify/recover them (#4680)"
    },
    preview_session_expiry_reaper: {
      cron: "*/5 * * * *",
      class: "PreviewSessions::ExpireJob",
      description: "Stop preview sessions whose TTL has passed so tunnel ports return to the pool (RDR-045)"
    },
    knowledge_evolution: {
      cron: "0 3 * * 2",
      class: "KnowledgeEvolutionJob",
      description: "Analyze knowledge gaps and recommend collector improvements (weekly)"
    },
    coordination_policy_evolution: {
      cron: "0 4 * * 3",
      class: "CoordinationPolicyEvolutionJob",
      description: "Generate coordination policy candidates for decomposition, recovery, and escalation (weekly)"
    },
    coordination_experiment_resolution: {
      cron: "0 */4 * * *",
      class: "CoordinationExperimentResolutionJob",
      description: "Check running coordination experiments for promotion readiness and mark winners"
    },
    agent_run_pattern_detector: {
      cron: "11-59/15 * * * *",
      class: "AgentRunPatternDetectorJob",
      description: "Detect goal-level failure patterns in agent runs and notify"
    },
    remediation_decision_outcomes: {
      cron: "13-59/15 * * * *",
      class: "RemediationDecisionOutcomeJob",
      description: "Evaluate outcomes for auto-applied self-heal remediations"
    },
    billing_period_management: {
      cron: "15 2 * * *",
      class: "BillingPeriodManagementJob",
      description: "Close due billing periods, issue invoices, and open the next active period"
    },
    temporal_patch_guard_sweep: {
      cron: "0 4 1 */3 *",
      class: "TemporalPatchGuardSweepJob",
      description: "Audit Temporal workflow patch guards against oldest running executions (quarterly)"
    },
    scheduled_mutation_sweep: {
      cron: "17 9 * * *",
      class: "ScheduledMutationSweepJob",
      description: "Run nightly full-suite mutation sweeps for opted-in Ruby projects"
    },
    dispatch_circuit_breaker_recovery: {
      cron: "1-59/5 * * * *",
      class: "DispatchCircuitBreakerRecoveryJob",
      description: "Check open dispatch circuit breakers for recovery to half_open"
    },
    apple_verification_withheld_run_sweep: {
      # Stagger onto a 5-minute offset (6) not used by any other maintenance
      # sweep so this run re-invokes withheld completions without crowding
      # the wall-clock burst that already loads stale_run_detector, the
      # docker/container/queue sweeps, or chat_idle_reaper.
      cron: "6-59/5 * * * *",
      class: "AppleVerificationWithheldRunSweepJob",
      description: "Re-invoke completion for runs withheld at the completion-verification gate (APPLE-ATTEMPT-013)"
    },
    apple_verification_dispatch: {
      # Run before the timeout and recovery sweeps. The job itself has a
      # global GoodJob concurrency key because release one has one Apple VM.
      cron: "7-59/5 * * * *",
      class: "AppleVerificationDispatchJob",
      description: "Admit and provision the fair Apple verification queue (APPLE-ATTEMPT-003)"
    },
    apple_verification_timeout: {
      # Stagger onto 5-minute offsets (8/9) adjacent to the withheld-run sweep
      # (6) so the Apple maintenance family shares the 5-minute window without
      # co-firing on the same minute.
      cron: "8-59/5 * * * *",
      class: "AppleVerificationTimeoutJob",
      description: "End Apple verification attempts that exceeded the attempt timeout (APPLE-ATTEMPT-004)"
    },
    apple_verification_recovery: {
      cron: "9-59/5 * * * *",
      class: "AppleVerificationRecoveryJob",
      description: "Reconcile in-flight Apple verification attempts against the VM ledger (APPLE-ATTEMPT-014)"
    },
    apple_verification_host_safety: {
      # Offset 10 runs after recovery (9) and before the next dispatch tick (12)
      # so a host-safety termination frees the worker slot within the same window,
      # staying clear of the offsets 1-5 wall-clock burst this family avoids.
      cron: "10-59/5 * * * *",
      class: "AppleVerificationHostSafetyJob",
      description: "Terminate running Apple verification VMs on an actual host-safety condition (APPLE-ATTEMPT-002)"
    },
    apple_verification_retry: {
      # Offset 11 follows host-safety so a re-enqueued retry is picked up by the
      # next dispatch tick (12) in the same window.
      cron: "11-59/5 * * * *",
      class: "AppleVerificationRetryJob",
      description: "Re-enqueue retryable Apple verification infrastructure failures (APPLE-ATTEMPT-010)"
    }
  }
end

# @spec RAILS-CONTROL-PLANE-020 RAILS-CONTROL-PLANE-021 RAILS-CONTROL-PLANE-026
if Rails.env.development?
  Rails.application.config.good_job.cron.merge!(
    pghero_query_capture: { cron: "* * * * *", class: "PgHeroCaptureQueryStatsJob" },
    pghero_space_capture: { cron: "17 3 * * *", class: "PgHeroCaptureSpaceStatsJob" },
    pghero_history_cleanup: { cron: "27 3 * * *", class: "PgHeroCleanHistoryJob" },
    # Hourly at a staggered minute, after the per-minute query capture has
    # refreshed interval samples. #5061
    pghero_overview_scan: { cron: "23 * * * *", class: "PgHeroOverviewScanJob", queue: "maintenance",
      description: "Scan the development PgHero Overview and file/update self-repo issues for actionable findings" }
  )
end

# TenantSetting-dependent config resolved in to_prepare so that the
# autoloaded TenantSetting model is fully available (not during boot).
# to_prepare runs after after_initialize on first boot, and again on
# each code reload in development. GoodJob reads these settings when
# the scheduler starts (after full boot), so the values are available.
Rails.application.config.to_prepare do
  Rails.application.config.good_job.max_threads = Paid::GoodJobConfig.max_threads
  Rails.application.config.good_job.queues = Paid::GoodJobConfig.queues
  Rails.application.config.good_job.poll_interval = Paid::GoodJobConfig.poll_interval
  Rails.application.config.good_job.shutdown_timeout = Paid::GoodJobConfig.shutdown_timeout
end

# Run orphan cleanup once at startup to catch resources leaked while the app was down.
# Only enqueue from the server process (not console, rake, or tests) to avoid
# duplicate startup enqueues across processes. The job's enqueue_limit: 1
# provides a secondary guard.
Rails.application.config.after_initialize do
  next unless Rails.application.config.good_job.enable_cron
  next unless Paid::GoodJobConfig.bootstrap_startup_jobs?

  "DockerOrphanCleanupJob".constantize.perform_later
  "AutoPickQueueBackfillJob".constantize.perform_later
  "AnalyzeIssueFollowupBackfillJob".constantize.perform_later
  "PoolReplenishmentJob".constantize.perform_later if "Containers::PoolManager".constantize.enabled?
end
