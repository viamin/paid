# EARS Specs: Temporal Orchestration

> Testable claims for the implemented Temporal orchestration layer. Status
> markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code (`grep -r TEMPORAL-ORCHESTRATION-001`).

## Client and Queue Topology

- [x] **TEMPORAL-ORCHESTRATION-033** — While open agent executions contain
  quality-gate, MCP provisioning or pre-clone proxy patch markers, the workflow
  SHALL recognize those markers through SDK deprecation while preserving the
  current activity sequence for newer, unmarked histories. A configured runtime
  bound SHALL NOT substitute for observing that those executions have closed
  (#6074).
  *Tests:* `spec/temporal/workflow_replay_fixtures_spec.rb`.
  *Code:* `Workflows::AgentExecutionWorkflow`.

- [x] **TEMPORAL-ORCHESTRATION-001** — The orchestration layer SHALL connect to
  Temporal through the official Ruby SDK and SHALL expose separate poll and
  agent task queues so polling workflows are isolated from agent-execution
  workloads.
  *Tests:* `spec/jobs/knowledge_evolution_job_spec.rb`, `spec/jobs/poll_workflow_health_check_job_spec.rb`.
  *Code:* `Paid.temporal_client`, `Paid.poll_task_queue`, `Paid.agent_task_queue`.

- [x] **TEMPORAL-ORCHESTRATION-011** — When the application's JSON dependency
  requires keyword options, Temporal clients, workers, and replay verification
  SHALL serialize and deserialize `json/plain` payloads with keyword arguments
  and without insecure object additions, so recorded workflow histories remain
  replayable.
  *Tests:* `spec/lib/paid/temporal_data_converter_spec.rb`,
  `spec/temporal/workflow_replay_fixtures_spec.rb`.
  *Code:* `Paid::TemporalDataConverter`, `Paid.temporal_client`,
  `Paid.temporal_worker_client`.

- [x] **TEMPORAL-ORCHESTRATION-035** — When a prompt-evolution or
  coordination-policy-evolution workflow is replayed from a `json/plain`
  history, the worker and replay verifier SHALL use
  `Paid::TemporalDataConverter` before workflow code runs. The compatibility
  path SHALL preserve the workflow's original identity, input scope, activity
  routing, retry policies, budget decisions, and retained business work; it
  SHALL NOT cancel, terminate, reset, restart, or mark the execution complete.
  A `RUNNING` execution or an empty pending-activity list SHALL NOT be reported
  as proof of forward progress. An opaque historical workflow-task failure is
  evidence of its recorded failure only: an operator SHALL retain the exact
  run identity, loaded worker identity, decoded failure, and a before/after
  progress receipt before any separately authorized recovery action.
  *Tests:* `spec/temporal/workflow_replay_fixtures_spec.rb`.
  *Code:* `Paid::TemporalDataConverter`, `Paid.temporal_worker_client`,
  `bin/temporal_worker`.

- [x] **TEMPORAL-ORCHESTRATION-023** — Before executing workflows, a worker
  SHALL eagerly load application constants outside workflow execution so
  deterministic lookup does not invoke Zeitwerk synchronization. Evolution
  workflows SHALL resolve
  autoload-managed application constants at workflow-file load time (worker
  boot), not from inside workflow execution. A cold worker that lazily
  resolves them during `execute` runs Zeitwerk's Monitor-locked directory
  autoload on the workflow thread, which the SDK's illegal-call tracer
  rejects as nondeterminism, failing the workflow task and leaving the
  execution retrying. Cold-worker replay verification SHALL boot a separate
  development replay process without eager loading, follow the historical
  route/activity/workflow boot order, prove the coordination-policy and
  prompt-evolution namespaces are still pending autoloads after activities and
  before workflows load, and replay each
  checked-in evolution history with `Paid::TemporalDataConverter` without a
  replay failure.
  *Tests:* `spec/lib/paid/temporal_worker_boot_spec.rb`,
  `spec/temporal/workflow_replay_fixtures_cold_worker_spec.rb`,
  `script/temporal/replay_cold_worker.rb`.
  *Code:* `bin/temporal_worker`, `Workflows::CoordinationPolicyEvolutionWorkflow`,
  `Workflows::PromptEvolutionWorkflow`, `Workflows::StrategyEvolutionWorkflow`,
  `Workflows::StyleGuideEvolutionWorkflow`.

## Worker Resource Sizing

- [x] **TEMPORAL-ORCHESTRATION-013** — When a Temporal worker receives a first
  INT or TERM signal, it SHALL request graceful cancellation outside Ruby's
  signal trap context and remove its readiness marker. A watchdog SHALL force
  exit when cancellation blocks. A repeated signal SHALL remove readiness and
  force exit.
  *Tests:* `spec/lib/paid/temporal_worker_shutdown_spec.rb`.
  *Code:* `Paid::TemporalWorkerShutdown`, `bin/temporal_worker`.

- [x] **TEMPORAL-ORCHESTRATION-002** — The orchestration layer SHALL derive the
  minimum database connection pool for Temporal workers from the selected worker
  mode, activity-slot counts, and heartbeat-thread overhead.
  *Tests:* `spec/lib/paid/temporal_worker_config_spec.rb`.
  *Code:* `Paid::TemporalWorkerConfig`.

- [x] **TEMPORAL-ORCHESTRATION-020** — Temporal activity execution SHALL publish
  coarse worker-ownership observations without exposing activity data or claiming
  to control task admission. The updater SHALL NOT use those observations to
  authorize a worker stop.
  *Tests:* `spec/temporal/activities/base_activity_spec.rb`,
  `spec/lib/paid/worker_readiness_spec.rb`.
  *Code:* `Activities::BaseActivity`, `Paid::WorkerReadiness`.

- [ ] **TEMPORAL-ORCHESTRATION-021** — Before an updater stops a ready Temporal
  worker, it SHALL obtain a quiescence acknowledgement through released public SDK
  slot-supplier contracts that closes
  new poll and eager task admission, includes every outstanding unused poll or
  eager reservation, and identifies each admitted task as either safely queued
  with its original attempt/deadline unspent or a tracked owner that finishes
  before the stop boundary. Outstanding unused poll permits SHALL NOT exceed
  their configured fixed poller capacity, separately for sticky workflow,
  nonsticky workflow and activity polls. Task-used notification SHALL return
  only that poll budget, retaining the execution slot and admission lock until
  SDK release. Eager reservations SHALL retain their execution-slot policy
  independently of the poll budget. Before reopening after replacement, it SHALL prove
  every original PID/start-time instance has exited; fresh target metadata or
  unknown process visibility SHALL NOT substitute for that proof.
  The acknowledgement and resume operations SHALL be
  non-blocking with respect to SDK notification callbacks. The acknowledgement
  deadline SHALL preserve `DEV_UPDATE_WORKER_DRAIN_POLL_COUNT` multiplied by
  `DEV_UPDATE_OVERMIND_POLL_INTERVAL`, including discovery and startup time;
  invalid or nonpositive budgets SHALL defer before admission requests. A requested final
  transport handshake SHALL be bounded and SHALL NOT retain admission locks
  after durable completion. On timeout, unknown
  state, abort, replacement, or a worker that lacks the capability, the updater
  SHALL defer adoption before stop and leave admission recoverable; it SHALL
  NOT infer safety from an activity-body count, force-cancel an owner, change
  queues, retries, deadlines, concurrency, or budgets. Missing worker readiness
  metadata SHALL NOT be treated as evidence that no Temporal worker is running:
  the updater SHALL defer unless the supervisor state itself verifies that no
  Temporal worker will be stopped (the configured Unix control socket is absent
  and no same-workspace orphaned supervisor tmux session the stop path would
  kill hosts a Temporal worker window, a present socket positively refuses a
  local connection as stale and no such orphaned worker-bearing session exists,
  or a successful running-Overmind inspection reports
  no Temporal worker processes). An inspection counts as successful only when
  its output matches the supervisor's process-status grammar; a zero exit
  status with unparseable output SHALL be treated as a failed inspection, not
  as a report of no Temporal worker processes. Any other failed inspection
  SHALL be treated as unknown; when an orphaned session cannot be inspected,
  the updater SHALL not drain it but SHALL leave the stop path to fail before
  setup with the session identity rather than force-killing it. The
  capability SHALL cover both poll and agent roles and every enabled eager path
  (#5326). A separately authorized legacy cancellation SHALL first verify the
  workflow's first-execution identity read-only, then address only the exact
  recorded `run_id` while omitting `first_execution_run_id`; RPC success SHALL
  NOT substitute for verified terminal execution.
  *Current code:* `bin/dev-update` defers safely for ready legacy workers, for a
  running Overmind that still reports Temporal workers whose readiness metadata
  is missing, and for a socket-less or stale-socket same-workspace orphaned
  supervisor session whose tmux windows host a Temporal worker that the stop
  path would force-kill.
  *Protocol and rollout:*
  `decisions/task-safe-worker-quiescence.md`.
  *Required tests:* `spec/lib/paid/worker_admission_spec.rb`,
  `spec/lib/paid/worker_admission_controller_spec.rb`,
  `spec/lib/paid/worker_admission_native_spec.rb`, `spec/lib/dev_update_spec.rb`.

## Durable Workflow Boundary

- [x] **TEMPORAL-ORCHESTRATION-003** — Durable multi-step automation SHALL run
  as Temporal workflows and activities under `app/temporal`, while lightweight
  recurring maintenance work remains in GoodJob.
  *Tests:* `spec/temporal/workflows/agent_execution_workflow_spec.rb`, `spec/config/good_job_configuration_spec.rb`.
  *Code:* `app/temporal/workflows/agent_execution_workflow.rb`, `config/initializers/good_job.rb`.

- [x] **TEMPORAL-ORCHESTRATION-005** — When the queue admits an agent
  execution workflow, the system SHALL mark the agent run `running` so
  provisioning/setup/preflight work appears as active execution rather than
  queued backlog.
  *Tests:* `spec/jobs/process_run_queue_job_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`.
  *Code:* `ProcessRunQueueJob`, `Activities::RunAgentActivity`,
  `AgentRun#start!`.

- [x] **TEMPORAL-ORCHESTRATION-006** — When a paused `create_feature` run has
  a persisted clarification-round identity, stale recovery SHALL leave it
  paused regardless of its age or the current issue `paid_state`. Paused
  executions without that run-owned clarification identity SHALL retain their
  existing bounded stale-recovery behavior.
  *Tests:* `spec/jobs/stale_run_detector_job_spec.rb`.
  *Code:* `AgentRun.awaiting_human_clarification`, `StaleRunDetectorJob`.

- [x] **TEMPORAL-ORCHESTRATION-008** — When stale recovery terminalizes a
  `create_feature` run with a persisted clarification-round identity and its
  issue retains both the needs-input label and stored questions, the system
  SHALL restore the issue to `needs_input` rather than leave the answer gate
  orphaned behind `failed`.
  *Tests:* `spec/jobs/stale_run_detector_job_spec.rb`.
  *Code:* `StaleRunDetectorJob`.

- [x] **TEMPORAL-ORCHESTRATION-007** — When a `create_feature` clarification
  comment is retried after GitHub accepted it but before local needs-input
  persistence completed, the system SHALL reconcile the persisted round
  identity against issue comments and SHALL not post a duplicate. Answering a
  round SHALL clear its identity so a later sparse brief can post a new round.
  *Tests:* `spec/temporal/activities/create_agent_run_activity_spec.rb`,
  `spec/services/clarifying_questions/clear_needs_input_spec.rb`.
  *Code:* `Activities::CreateAgentRunActivity`,
  `ClarifyingQuestions::ClearNeedsInput`.

- [x] **TEMPORAL-ORCHESTRATION-009** — When an issue has a pending
  clarification round (`needs_input` state, needs-input label, or stored
  questions), Paid SHALL reject a `create_pr` run before it can change the
  issue state. Other run goals SHALL leave that state unchanged. A queued
  `create_feature` run resumed after answers clear the pending data MAY
  transition the issue to `in_progress`. A positive
  `last_analyzer_sufficient_context` from a recent analyzer pass SHALL
  bypass the stale `needs_input_questions` check (the analyzer's verdict is
  authoritative when it has confirmed the question is answered) while
  preserving the rejection for an unresolved `paid_state: "needs_input"` or
  needs-input label (#4196).
  *Tests:* `spec/temporal/activities/create_agent_run_activity_spec.rb`
  ("rejects a create_pr run for an issue awaiting clarification without changing its state",
  "rejects a resumed create_pr run for an issue awaiting clarification without changing its state",
  "starts a create_pr run when the analyzer verdict confirmed sufficient context
  even though needs_input_questions is stored").
  *Code:* `Activities::CreateAgentRunActivity`,
  `ClarifyingQuestions::ClearNeedsInput`.

- [x] **TEMPORAL-ORCHESTRATION-010** — When the startup
  `CreateAgentRunActivity` call at the top of `AgentExecutionWorkflow#execute`
  raises (most commonly a non-retryable `IssueAwaitingInput` from
  `reject_create_pr_awaiting_input!`), the workflow SHALL mark the underlying
  `AgentRun` as failed with the actual rejection message before re-raising, so
  Temporal's terminal failure no longer leaves the row stuck at `running` while
  `StaleRunDetectorJob` repeatedly requeues it for the same blocked work
  (#4196). The startup booking runs from the same rescue block that handles
  later workflow failures; a successful startup unwinds into the regular
  `begin` / `rescue` block. Cancellations are re-raised unwrapped (no failed
  status write), and the workflow's existing cleanup path continues to run via
  `ensure`. The unwrap uses the same `unwrap_error_message` helper already in
  use for later failures so the recorded message is the actionable
  application error, not "Activity task failed".
  *Tests:* `spec/temporal/workflows/agent_execution_workflow_spec.rb`
  ("marks the run failed when startup CreateAgentRunActivity raises a non-retryable ApplicationError",
  "still runs the cleanup block when startup CreateAgentRunActivity fails",
  "does not write a failed status when startup CreateAgentRunActivity raises CanceledError",
  "uses the unwrapped ApplicationError message rather than 'Activity task failed'").
  *Code:* `Workflows::AgentExecutionWorkflow#execute`.

- [x] **TEMPORAL-ORCHESTRATION-012** — When queue admission encounters a
  uniqueness violation, it SHALL roll back its transaction or nested savepoint
  before looking up an existing active run. If an active run matches the work,
  admission SHALL match on either the issue or the source PR within the project
  and return it as a duplicate; otherwise it SHALL re-raise the
  original uniqueness error. Failed admission SHALL roll back enhancement-round
  accounting, SHALL leave the caller's transaction usable, and SHALL NOT enqueue
  queue processing.
  *Tests:* `spec/temporal/activities/queue_agent_run_activity_spec.rb`,
  `spec/temporal/activities/queue_agent_run_activity_concurrency_spec.rb`.
  *Code:* `Activities::QueueAgentRunActivity#execute`.

- [x] **TEMPORAL-ORCHESTRATION-022** — When an agent-run admission commits,
  a UI broadcast or render failure SHALL be logged with the persisted run ID
  and SHALL NOT prevent its immediate `ProcessRunQueueJob` dispatch. A retry
  that finds the committed queued run SHALL return that same run and re-enqueue
  the existing queue processor without creating a replacement run or consuming
  another admission allocation. Before admitting a new run, the activity SHALL
  decline admission while database migrations are pending so newly loaded
  execution paths do not receive work against a known-unready schema. The
  inspection SHALL cover every configured migration database without replacing
  the caller's active connection, losing tenant context, or ending its transaction.
  *Tests:* `spec/temporal/activities/queue_agent_run_activity_spec.rb`,
  `spec/models/agent_run_spec.rb`.
  *Code:* `Activities::QueueAgentRunActivity#execute`,
  `AgentRun#broadcast_project_updates`.

- [x] **TEMPORAL-ORCHESTRATION-014** — When a new agent workflow needs a
  proxy-health check before clone or push, it SHALL schedule the existing
  `CheckProxyHealth` activity on the existing poll queue without increasing
  worker capacity, changing tenant context, or changing its 30-second execution
  bound, 600-second recovery deadline or retry backoff. A Temporal patch SHALL
  preserve the original queue and timeout conversion when replaying unpatched
  histories. A schedule-to-start failure SHALL report unavailable worker
  execution rather than an observed endpoint outage; execution timeout and
  exhausted recovery SHALL remain distinct, and an observed unhealthy endpoint
  SHALL be identified only by its actual SDK-decoded failure cause. A zero
  final start-event ID alone SHALL NOT establish that earlier retries never
  executed; unobserved schedule-to-close exhaustion SHALL remain unknown
  recovery exhaustion. Configuration errors
  and cancellations SHALL not be converted into proxy-outage evidence. After
  successful agent execution, these control failures SHALL select the existing
  finite container-retention/recovery path; before successful execution they
  SHALL retain ordinary cleanup. Neither path SHALL skip health checks, push
  without authorization, report success or fabricate a result commit (#5240).
  *Tests:* `spec/temporal/workflows/agent_execution_workflow_proxy_health_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_spec.rb`,
  `spec/temporal/workflow_replay_fixtures_spec.rb`,
  `spec/temporal/activities/check_proxy_health_activity_spec.rb`.
  *Code:* `Workflows::AgentExecutionWorkflow#ensure_proxy_healthy`.

- [x] **TEMPORAL-ORCHESTRATION-015** — When a new agent workflow must publish
  a quality-gate, startup or execution failure, it SHALL schedule the existing
  locked `MarkAgentRunFailed` activity on existing poll/control capacity with
  its unchanged 30-second execution and three-attempt retry bounds, and a
  120-second total scheduling/recovery bound. Unpatched histories SHALL retain
  their original routing, options and secondary-error behavior. New histories
  SHALL preserve the original execution failure if bounded bookkeeping fails,
  report the unavailable operation and retain normal cleanup/janitor handling.
  Cancellation SHALL not become a fabricated failure, late failure publication
  SHALL not overwrite a successful/cancelled terminal state, and long AI work,
  authority, retry allowances and resource capacity SHALL remain unchanged
  (#5248).
  *Tests:* `spec/temporal/workflows/agent_execution_workflow_terminal_control_spec.rb`,
  `spec/temporal/activities/mark_agent_run_failed_activity_spec.rb`,
  `spec/temporal/workflow_replay_fixtures_spec.rb`.
  *Code:* `Workflows::AgentExecutionWorkflow#execute`.

- [x] **TEMPORAL-ORCHESTRATION-016** — When a new report-only acceptance-audit
  workflow reaches terminal success, failure, or cancellation, Paid SHALL
  resolve cleanup ownership through a cancellation-detached activity on
  bounded poll/control capacity before scheduling cleanup, so an
  already-cancelled workflow token cannot skip owned-resource cleanup and the
  resolver is never queued behind a saturated agent pool. It SHALL skip
  container, MCP/tool-sidecar, service, worktree, and janitor commands only
  when their durable run references and execution-resource ledger show no
  owned resource. Persisted references and active ledger/worktree records,
  including resources from a resumed run, SHALL retain the matching existing
  cleanup, cancellation behavior, finite retention, and janitor path. A
  resolver failure SHALL retain legacy cleanup; it SHALL not move expensive
  cleanup to the poll queue, alter terminal failure publication, mint a retry,
  or alter closeout authority. The `cleanup-owned-resources-v1` Temporal patch
  SHALL preserve cleanup commands for unpatched histories (#5266).
  *Tests:* `spec/temporal/workflows/agent_execution_workflow_terminal_control_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_cleanup_ownership_spec.rb`,
  `spec/temporal/workflows/base_workflow_spec.rb`,
  `spec/temporal/activities/resolve_cleanup_ownership_activity_spec.rb`,
  `spec/temporal/workflow_replay_fixtures_spec.rb`.
  *Code:* `Workflows::AgentExecutionWorkflow#resolve_cleanup_ownership`,
  `Activities::ResolveCleanupOwnershipActivity`, `AgentRuns::CleanupOwnership`.

- [x] **TEMPORAL-ORCHESTRATION-017** — When a post-push source-closure
  assessment needs to publish waiting recovery state, both the original agent
  workflow and the narrow recovery workflow SHALL schedule only the existing
  `ParkSourceClosureRecovery` activity through existing poll/control capacity,
  retaining its 30-second execution bound, existing retry semantics and a
  120-second total scheduling/recovery bound. The long assessment and agent
  activities SHALL retain their original queue, and a per-workflow Temporal
  patch SHALL preserve legacy commands and options for replay. Bounded
  publication failure SHALL remain an actionable failure without creating a
  PR, marking completion, bypassing assessment, changing authority/retry
  allowances, or overwriting a late terminal state. The detached short
  `EnqueueJanitor` scheduling operation SHALL use the same existing control
  capacity and a finite 120-second total bound for new histories, while
  expensive cleanup remains on its original route and a failed enqueue does
  not claim cleanup completed (#5268).
  *Tests:* `spec/temporal/workflows/agent_execution_workflow_spec.rb`,
  `spec/temporal/workflows/source_closure_recovery_workflow_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_terminal_control_spec.rb`,
  `spec/temporal/workflow_replay_fixtures_spec.rb`.
  *Code:* `Workflows::AgentExecutionWorkflow#park_source_closure_recovery`,
  `Workflows::SourceClosureRecoveryWorkflow#park_source_closure_recovery`,
  `Workflows::AgentExecutionWorkflow#execute`.

- [x] **TEMPORAL-ORCHESTRATION-018** — When `AgentExecutionWorkflow`
  completes a run that pushed to an existing pull request, the
  `CompleteExistingPrRun` activity SHALL keep its existing agent queue, finite
  start-to-close deadline, and existing retry policy, and SHALL derive its
  internal assessment, comparison-read, update-summary, and publication
  budgets from the activity's actual
  remaining deadline rather than introducing independent fixed timeouts, with
  each bounded comparison read's elapsed time deducted from the shared
  deadline before its model request is admitted. The
  bounded poll/control queue SHALL continue to carry only established bounded
  control bookkeeping (failure publication, cleanup-ownership resolution,
  janitor scheduling); the completion activity's AI and GitHub work SHALL stay
  on the agent queue. When the activity raises the typed
  `ConflictRepairScopeRejected` review stop, the workflow SHALL publish that
  exact failure type on the run (normal PR/run/UI/API/MCP representations)
  through the existing failure-marking path, SHALL preserve the recorded
  result-commit SHA and workflow history, and SHALL retain the existing
  diagnostic container-retention and janitor ownership. A slow or unavailable
  PR publication SHALL NOT convert the stop into a generic timeout nor
  trigger rerun of coding/push work (#5310).
  *Tests:* `spec/temporal/workflows/agent_execution_workflow_spec.rb`,
  `spec/temporal/activities/complete_existing_pr_run_activity_spec.rb`.
  *Code:* `Workflows::AgentExecutionWorkflow#execute`,
  `Activities::CompleteExistingPrRunActivity`.

- [x] **TEMPORAL-ORCHESTRATION-019** — When `CreateAgentRunActivity` resumes
  an existing `AgentRun` that is `queued` or in the scheduler's pre-agent
  `running` state, Paid SHALL record secret-free,
  per-stage start, completion, and failure diagnostics for runner
  revalidation, feature assessment, issue-state publication, model selection,
  prompt preparation, user-settings/tier validation, marketplace attachment,
  policy evaluation, configuration-bundle assignment, and strategy selection.
  Each diagnostic SHALL identify only the run, tenant/project scope, Temporal
  attempt, stage, outcome, and elapsed time; it SHALL NOT include prompts,
  credentials, provider payloads, or exception messages. Before every resumed
  setup stage, Paid SHALL verify that the activity attempt still owns the
  queued-run resume attempt and that the run is not terminal. A superseded, cancelled, or
  late attempt SHALL stop before it can admit `RunAgent` work or overwrite a
  newer terminal outcome. Paid SHALL recheck this condition immediately before
  returning the resumed setup result, and `RunAgent` SHALL reject an already
  terminal run before it starts agent work. Retried setup SHALL retain the original run and
  workflow identity, tolerate already-persisted idempotent side effects, and
  remain bounded by the existing activity deadline and retry policy (#5356).
  The resumed startup result SHALL preserve the persisted TDD phase and runner
  identity, so eligible successful `test_fixing` runs, including no-change
  results, reach the existing bounded refactor transition. Returning to test
  review, cancellation and follow-up admission SHALL retain their existing gates.
  Shared result construction SHALL preserve existing goal-specific deadline
  contracts, including the queued verification-audit budget.
  Post-start provisioning bookkeeping SHALL preserve resume ownership and
  terminal evidence persisted after the scheduler loaded the run.
  *Tests:* `spec/temporal/activities/create_agent_run_activity_spec.rb`,
  `spec/jobs/process_run_queue_job_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_spec.rb`.
  *Code:* `Activities::CreateAgentRunActivity#resume_queued_run`,
  `Activities::RunAgentActivity#execute`, `Workflows::AgentExecutionWorkflow#execute`,
  `ProcessRunQueueJob#record_provisioning_start!`.

- [D] **TEMPORAL-ORCHESTRATION-004** — When deployment requirements justify a
  hosted Temporal topology, the orchestration layer SHALL update this segment to
  describe the shipped operational model and its verification evidence.

- [x] **TEMPORAL-ORCHESTRATION-024** — Custom slot permits released by native
  worker threads SHALL retain Ruby GC roots until a Ruby thread can safely
  unregister them. Activity heartbeats SHALL release the Ruby GVL while Core
  may wait for a Ruby slot notification. Source dependency builds SHALL provision
  checksum-verified tools before Bundler and retry bounded transient download
  failures. Worker boot SHALL activate locked
  dependencies before readiness helpers load JSON. Pre-Rails deployment identity
  capture SHALL load the trusted-measurement registry before its namespace
  consumers. Explicit fixed poller
  behavior SHALL preserve admission's configured budgets even when an SDK
  default would auto-enroll in autoscaling. SDK adoption SHALL preserve saved workflow replay,
  activity heartbeat delivery, and admission-lock release across completion
  and cancellation. Native lifecycle acceptance SHALL run in a bounded
  subprocess so a VM crash or deadlock is reported as a failure.
  *Tests:* `spec/lib/paid/worker_admission_native_spec.rb`,
  `spec/lib/paid/temporal_worker_dependency_boot_spec.rb`,
  `spec/lib/setup_script_spec.rb`, `spec/temporal/workflow_replay_fixtures_spec.rb`.
  *Code:* `Gemfile`, `bin/temporal_worker`, `Paid::WorkerAdmission`.

- [x] **TEMPORAL-ORCHESTRATION-036** — While a worker serves the configured
  poll-role operating profile (workflow slots 4, activity slots 2, workflow
  pollers 4, activity pollers 2) with the application's actual payload
  converter and the actual `Activities::BaseActivity` periodic-heartbeat
  structure — an activity thread recording heartbeats while a worker thread
  executes the activity body — activity heartbeat recording and custom
  slot-used notifications SHALL interleave without halting task polling, and
  the bounded subprocess acceptance SHALL complete its finite task set within
  its deadline, including newly queued work started after sustained
  heartbeat/notification overlap. The acceptance SHALL NOT widen the profile
  (slots, pollers, or timeouts), replace the custom slot supplier, disable
  heartbeats or cancellation, or invoke a private bridge. Earlier
  finite-task acceptance at a different profile SHALL NOT substitute for this
  property (#5552).
  *Tests:* `spec/lib/paid/worker_admission_native_spec.rb`,
  `spec/fixtures/worker_admission_operating_profile.rb`.
  *Code:* `Gemfile`, `Paid::WorkerAdmission`,
  `Activities::BaseActivity#with_periodic_heartbeat`.

- [x] **TEMPORAL-ORCHESTRATION-025** — New GitHub poll histories SHALL scan
  at most ten PRs per activity page within an immutable issue-ID upper bound,
  limit database candidates before authorization and GitHub reads, cover
  discovery and authorization with periodic activity heartbeats,
  execute each completed page's automation decisions before requesting another
  page, refresh poll progress between PR handoffs, and retain notification
  inputs from completed pages. Cursor advancement
  SHALL tolerate closed or deactivated earlier PRs without skipping later work.
  Unauthorized candidates SHALL advance the cursor without admitting agent work.
  Rate-budget exhaustion, including GitHub rate-limit exceptions during signal
  collection, SHALL preserve collected decisions and end the pass.
  Notification coverage SHALL exclude PRs at and after the interruption.
  A returnable page's diagnostics SHALL commit atomically without acknowledging
  actionable decisions. An uncaught error, metadata write failure, or lost
  activity completion SHALL leave actionable work eligible for retry without a
  GitHub update. Only a no-action observation SHALL advance the unchanged-state
  scan timestamp; ordinary admission deduplication and finite budgets SHALL
  remain authoritative. Cache invalidation failure after the diagnostics commit
  SHALL NOT fail the handoff. Activity
  failure SHALL remain unavailable coverage, and cancellation and
  authentication failures SHALL propagate. Recorded unpaged histories SHALL
  retain their existing command sequence.
  *Tests:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/temporal/workflows/git_hub_poll_workflow_spec.rb`,
  `spec/temporal/workflow_replay_fixtures_spec.rb`.
  *Code:* `Activities::ScanPaidPrsActivity`, `Workflows::GitHubPollWorkflow`.

- [x] **TEMPORAL-ORCHESTRATION-026** — When a running poll workflow has a
  server-observed activity heartbeat within the project's existing staleness
  window, the health checker SHALL NOT restart it solely because persisted
  step progress is stale. Absent or stale activity heartbeats SHALL retain
  existing stale-workflow recovery without changing activity deadlines or
  retry budgets.
  *Tests:* `spec/jobs/poll_workflow_health_check_job_spec.rb`,
  `spec/services/project_workflow_manager_spec.rb`.
  *Code:* `PollWorkflowHealthCheckJob`, `ProjectWorkflowManager.workflow_status`.

- [x] **TEMPORAL-ORCHESTRATION-037** — Given the poll role's durable readiness
  observations, persisted poll progress and server-observed activity
  heartbeats, a poll progress classifier SHALL distinguish a progressing poll
  role, a legitimately long activity, a stalled poll worker, an idle role
  without server-owned poll work, an absent worker and an unobservable system,
  publishing the state with its evidence. A poll worker SHALL classify
  `stalled` only when its process is proved alive under a fresh inventory —
  a fresh readiness heartbeat, or a locally readable role marker whose pid and
  process start-time identity still match a live process — and no actively
  polling project has fresh poll progress or a fresh server-observed activity
  heartbeat while at least one poll workflow remains running. A server
  visibility failure SHALL classify `unknown`; absent, stale or locally
  unverifiable readiness SHALL NOT authorize stopping any worker. The
  classifier SHALL bound recovery for `stalled` to a single admission-aware
  restart of the poll role only, preserving workflow histories, retry
  budgets, activity deadlines and the agent role, and SHALL NOT define
  cancellation, workflow reset, retry renewal, a force-stop or an unverified
  repeat as recovery (#5552).
  *Tests:* `spec/services/temporal_workers/classify_poll_progress_spec.rb`,
  `spec/jobs/poll_workflow_health_check_job_spec.rb`.
  *Code:* `TemporalWorkers::ClassifyPollProgress`,
  `PollWorkflowHealthCheckJob`.

- [x] **TEMPORAL-ORCHESTRATION-027** — Overlapping local worker generations
  SHALL share the configured SDK execution-slot budget per role and task type,
  including unused reservations, until SDK release. Budget mismatches SHALL
  fail before readiness; missing or replaced pool files SHALL NOT mint another
  budget; process exit SHALL release leases. Local activities
  SHALL remain able to finish an admitted workflow during drain. Their shared
  execution leases SHALL NOT own the workflow/remote-activity admission gate;
  the parent workflow task retains that gate until SDK release.
  *Tests:* `spec/lib/paid/worker_admission/slot_pool_spec.rb`,
  `spec/lib/paid/worker_admission_spec.rb`.
  *Code:* `Paid::WorkerAdmission::SlotPool`, `Paid::WorkerAdmission.tuner`.

- [x] **TEMPORAL-ORCHESTRATION-028** — A local rolling handoff SHALL verify
  complete live old and replacement cohorts, distinct immutable replacement
  source, compatible shared budgets and operator-confirmed workflow
  compatibility before fencing old admission. Readiness SHALL bind to the
  actual gate path and inode; recovery and retirement SHALL revalidate the
  complete cohort. Before reopening replacement admission, the controller SHALL
  validate every victim gate without waiting for another gate to drain. A changed
  private regular victim gate SHALL block retirement without a termination
  signal. During forward drain, replacement admission MAY resume only after
  revalidating original boot/process identities, both sources, the complete
  cohort, replacement readiness, unchanged shared pool manifests and leases,
  and owned old fences. The journal SHALL retain the blocker and pool ownership
  while the gate stays replaced; original workers SHALL remain fenced and alive.
  A restored original gate SHALL clear the recorded blocker. Other validation failures
  SHALL fence both generations. Serving recovery SHALL NOT authorize gate
  rebinding, retirement, completion or another generation. Linux retirement
  recovery MAY retire an original process only while all current victim gates
  are exclusive, original boot/source/pool/process identities and fences remain
  verified, and complete per-descriptor kernel lock observations establish no
  shared FLOCK with a visible positive control in the same PID/mount namespace.
  The controller SHALL repeat observations until the descriptor inventory is
  stable; a descriptor that appears during an observation SHALL prevent that
  observation from authorizing retirement.
  Renamed or deleted gate locks SHALL block retirement. Incomplete visibility
  SHALL leave retirement unavailable without stopping a verified replacement.
  Empty descriptor lists and global lock scans SHALL NOT authorize retirement.
  Recorded original gate identities and once-only signal intent SHALL persist
  across interruption. Gate
  identities SHALL be revalidated before retirement. It SHALL retire only quiescent
  original process instances. Drain timeout and controller interruption SHALL
  preserve admitted work and a resumable journal, with durable per-pool ownership
  until the handoff ends. Termination intent SHALL prevent repeated signals
  during recovery. Rollback SHALL drain the
  replacement before reopening old admission. Unknown identities, legacy
  capabilities, source changes or foreign requests SHALL defer without
  cancellation, forced exit, queue changes or increased concurrency.
  *Tests:* `spec/lib/paid/rolling_worker_handoff_spec.rb`,
  `spec/lib/paid/worker_admission_native_spec.rb`.
  *Code:* `bin/dev-roll-workers`, `bin/lib/rolling_worker_handoff.py`.

- [x] **TEMPORAL-ORCHESTRATION-029** — While CloneRepo performs bounded
  CodeGraph initialization and installation, it SHALL send periodic activity
  heartbeats and propagate activity cancellation. Optional setup failure SHALL
  remain nonfatal. The existing activity, heartbeat and command deadlines and
  finite retry policy SHALL remain unchanged.
  *Tests:* `spec/temporal/activities/clone_repo_activity_spec.rb`.
  *Code:* `Activities::CloneRepoActivity`.

- [x] **TEMPORAL-ORCHESTRATION-030** — When an SDK workflow-task interruption
  escapes `AgentExecutionWorkflow` without an application outcome, new histories
  SHALL propagate the same interruption without scheduling cleanup, janitor,
  failure-publication, or infrastructure-requeue activities. Successful outcomes,
  application failures, and cancellation SHALL retain their existing bounded
  cleanup. A patch selected before the first activity SHALL preserve legacy
  command ordering for unpatched histories; it SHALL not claim to repair histories
  already contaminated by interruption-time cleanup (#6148).
  *Tests:* `spec/temporal/workflows/agent_execution_workflow_terminal_control_spec.rb`.
  *Code:* `Workflows::AgentExecutionWorkflow#execute`.

- [x] **TEMPORAL-ORCHESTRATION-031** — Default slot-pool storage SHALL share
  one identity across worker generations in the same workspace and container
  boot, and use a different directory after a host or container restart.
  Individual worker PIDs SHALL NOT partition that budget. Unknown boot identity
  SHALL fail closed; explicit shared-directory overrides SHALL remain unchanged.
  Existing pool replacement and capacity checks SHALL remain authoritative.
  *Tests:* `spec/lib/paid/worker_admission_pool_directory_spec.rb`,
  `spec/lib/paid/worker_admission/slot_pool_spec.rb`.
  *Code:* `Paid::WorkerAdmission.slot_pool_directory`, `bin/temporal_worker`.

- [x] **TEMPORAL-ORCHESTRATION-032** — When failure bookkeeping did not settle
  a running run, the stale-run detector MAY record failure before the normal
  execution-age cutoff only after a fresh FAILED observation for its exact
  stored workflow identity (including a recorded execution run ID), completed
  latest owned cleanup phases and no remaining container, runner or service
  container identities. Retained worktree records SHALL be marked cleaned;
  their paths and service configuration history SHALL be preserved without
  repeating cleanup. It SHALL inspect at most five candidates per
  sweep using nonretrying status reads bounded to five seconds each, then
  recheck running state, identity and cleanup under lock. It SHALL preserve
  finished runs, withheld verification, human issue decisions, original scope
  evidence and retry counters; unknown or live workflows SHALL retain existing
  recovery. It SHALL send no workflow command or renew execution authority.
  *Tests:* `spec/jobs/stale_run_detector_job_terminal_workflow_spec.rb`,
  `spec/jobs/stale_run_detector_job_spec.rb`.
  *Code:* `StaleRunDetectorJob`.

- [x] **TEMPORAL-ORCHESTRATION-034** — While `RunAgent` waits for a container
  execution or model-recovery operation, it SHALL submit periodic Temporal
  heartbeats without treating provider output as heartbeat evidence. It SHALL
  record bounded, secret-free stage observations before the first heartbeat RPC,
  after the server acknowledges it, and for a delivery failure. A heartbeat
  delivery failure SHALL stop the in-flight execution cooperatively and propagate
  to the existing finite activity retry policy; it SHALL not be swallowed as
  provider failure, stop the shared container, or fabricate progress. The retry
  SHALL be able to reconnect to the still-running container. Healthy quiet
  execution SHALL remain live, while a genuinely hung provider remains bounded
  by its existing execution timeout.
  Run-scoped heartbeat observations during preflight and post-run bookkeeping
  SHALL NOT enable main-output loop detection in those stages.
  Cancellation and a late attempt's terminal-state guard SHALL retain their
  existing cleanup and ownership behavior (#5969).
  *Tests:* `spec/temporal/activities/run_agent_activity_spec.rb`,
  `spec/services/containers/provision_spec.rb`.
  *Code:* `Activities::RunAgentActivity#with_periodic_heartbeat`,
  `Containers::Provision#cancel_current_execution`.
