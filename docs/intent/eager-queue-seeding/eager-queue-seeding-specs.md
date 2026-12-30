# EARS Specs: Eager Queue Seeding

> Testable claims for eagerly seeding eligible issues into the auto-pick
> queue and rechecking that eligibility at dequeue time (RDR-032). Status
> markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r EAGER-QUEUE-001`).

## Single-issue seeding

- [x] **EAGER-QUEUE-001** — When an eligible issue is enqueued for an
  auto-pick-enabled project, the system SHALL create one queued automatic
  `AgentRun` (with a resolved agent type) via `find_or_create_by!` against
  the unique-active-run index, so concurrent enqueue attempts resolve to the
  same run rather than producing duplicates.
  *Code:* `Issues::EnqueueEligible#call`, `Issues::EnqueueEligible#blocking_runs`.
  *Test:* `spec/services/issues/enqueue_eligible_spec.rb`.

- [x] **EAGER-QUEUE-002** — When Auto-Pick is disabled for a project, the
  enqueue path SHALL create no new run, so stale sync or retry work cannot
  recreate queued Auto-Pick runs after the operator turns the feature off.
  *Code:* `Issues::EnqueueEligible#call` (auto_pick_enabled guard).
  *Test:* `spec/services/issues/enqueue_eligible_spec.rb`,
  `spec/models/project_spec.rb`.

## Bulk seeding

- [x] **EAGER-QUEUE-003** — When all currently-eligible issues for a project
  are seeded at once, the system SHALL iterate the eligible scope in batches
  and delegate to the single-issue path per issue (no bulk upsert), counting
  created, existing, and skipped runs for observability.
  *Code:* `Issues::BulkEnqueueEligible#call`,
  `Issues::BulkEnqueueEligible#each_eligible_issue`.
  *Test:* `spec/services/issues/bulk_enqueue_eligible_spec.rb`.

- [x] **EAGER-QUEUE-017** — The periodic eligibility sweep SHALL process a
  bounded, ID-snapshotted page of active Auto-Pick projects and bounded,
  ID-cursored pages of each project's eligible issues. It SHALL persist its
  continuation cursor and original project-page boundary in job arguments,
  retry a failed project page once from its prior cursor without blocking other
  projects, and defer a twice-failed project to the next scheduled cycle so the
  snapshotted project set can finish even when a project persistently fails or
  later projects are created during the cycle. Per-project hold reconciliation
  SHALL run only on the first issue page. Each page SHALL report project and
  issue counts, duration, allocations, and numeric peak RSS in KiB when supplied
  by the operating system; an unavailable RSS source SHALL remain explicitly
  absent (#5217).
  *Code:* `AutoPickEligibilitySweepJob#perform`,
  `Issues::BulkEnqueueEligible#candidate_page`.
  *Test:* `spec/jobs/auto_pick_eligibility_sweep_job_spec.rb`,
  `spec/services/issues/bulk_enqueue_eligible_spec.rb`.

## Reactive seeding triggers

- [x] **EAGER-QUEUE-004** — The system SHALL seed eligible issues on issue
  lifecycle events rather than only on a scheduler tick: per-issue on an
  incremental GitHub sync, in bulk on a full sync or project import, in
  bulk when `auto_pick_enabled` is toggled on, and per-dependent when a
  blocking issue closes.
  *Code:* `FetchIssuesActivity#seed_eligible_issues`,
  `Project#seed_eligible_issues`, `Issue#enqueue_newly_unblocked_dependents`,
  `AutoPickQueueBackfillJob`, `AutoPickEligibilitySweepJob`.
  *Test:* `spec/temporal/activities/fetch_issues_activity_spec.rb`,
  `spec/models/project_spec.rb`, `spec/models/issue_spec.rb`.

## Dequeue-time eligibility recheck

- [x] **EAGER-QUEUE-005** — When the scheduler is about to claim a queued
  auto-pick run tied to an issue, the system SHALL re-check that issue's
  eligibility at dequeue time, and SHALL cancel the run (freeing its slot
  and removing it from the dashboard preview) when the issue is no longer
  eligible — skip label, new blocking dependency, closed issue, or paused —
  so the re-enqueue hooks can recreate it if the issue becomes eligible
  again. An open issue's internal `paid_state` SHALL NOT by itself cancel
  the run. The persisted cancellation reason SHALL explain that the issue is
  no longer eligible for automatic work and that it will be queued again when
  it becomes eligible; it SHALL NOT expose an internal RDR identifier.
  *Code:* `AgentRuns::RecheckIssueEligibility#call`,
  `AgentRuns::RecheckIssueEligibility#cancel_run`,
  `ProcessRunQueueJob` recheck invocation.
  *Test:* `spec/services/agent_runs/recheck_issue_eligibility_spec.rb`,
  `spec/jobs/process_run_queue_job_spec.rb`.

- [x] **EAGER-QUEUE-006** — The dequeue recheck SHALL apply only to
  eagerly-seeded auto-pick runs tied to an issue, and SHALL skip manual
  runs, runs with no issue, and `review` goals.
  *Code:* `AgentRuns::RecheckIssueEligibility#recheck_applicable?`.
  *Test:* `spec/services/agent_runs/recheck_issue_eligibility_spec.rb`.

## Failed-run re-enqueue backoff

- [x] **EAGER-QUEUE-007** — When a failed run makes an issue re-enter the
  queue, the system SHALL delay re-enqueue by Sidekiq's exponential curve
  `(n**4) + 15 + jitter` seconds (n = consecutive auto-pick failure count
  for the latest failed goal minus one), bounded so the count saturates at 50.
  Successful runs for another goal SHALL not reset the failure count. Clearing
  retry abandonment SHALL start a new backoff window, so first retries are
  fast and persistently broken issues taper out rather than cycling forever.
  Re-enqueues following a non-`failed` state transition SHALL be immediate.
  *Code:* `Issue#auto_pick_reenqueue_delay`,
  `Issue#consecutive_auto_pick_failure_count`,
  `Issue#enqueue_self_if_became_auto_pick_eligible`,
  `Issues::ReenqueueEligibleJob`.
  *Test:* `spec/models/issue_spec.rb`.

- [x] **EAGER-QUEUE-018** — When an auto-picked issue-attached `create_pr`
  run fails without a pushed revision, PR, or other observable implementation
  work, the failed-run re-enqueue SHALL be claimed through the shared retry
  mechanism before `Issues::EnqueueEligible` creates a successor. The issue
  SHALL retain its existing Sidekiq-style delay, retry cap, abandonment-reset
  boundary, project gate, labels, dependencies, trust, budget, provider-cap,
  and queue-admission checks. A run awaiting in-place rate-limit recovery or
  a run with a PR, published or retained unpublished revision, or
  partial-closeout continuation SHALL not
  mint a blind replacement; duplicate callbacks, delayed jobs, and sweeps
  SHALL converge on one active implementation run. Ordinary
  `create_pr` admission (`Issues::EnqueueEligible`, including periodic
  sweeps, delayed re-enqueues, and sync-driven seeding) SHALL honor the same
  produced-work (including a retained unpublished revision before execution
  counters or the published result are recorded) and rate-limit-recovery
  refusals the shared policy records
  for a still-current failed `create_pr` producer on the same issue: it SHALL
  NOT mint a fresh implementation attempt while that refusal stands, whether
  the producer was manual or automatic (#4989 acceptance bypass). A queued
  automatic source-issue `create_pr` run without `auto_pick` that races this
  guard SHALL be cancelled before execution while retaining the producer's
  immutable result and its actionable recovery or PR-review handoff; the
  cancellation reason SHALL distinguish in-place rate-limit recovery, whose
  re-queue the parked producer owns, from preserved produced work. An
  ordinary existing-PR repair — a run carrying a source
  `source_pull_request_number`, or attached to an issue row that is itself a
  pull request — SHALL NOT be treated as replacement coding and SHALL NOT be
  cancelled by this guard. A retryable
  partial-closeout reconciliation with
  recorded gaps SHALL defer to normal eligibility, which verifies its current
  assessment before admitting a continuation. Failures created before the authorized operator reset
  window (`runner_retry_failure_window_reset_at`) SHALL NOT hold admission,
  and explicitly authorized continuations (`Issues::RequestContinuation`)
  remain outside this guard. A `no_output`-status source or an
  `analyze_issue` goal SHALL be unaffected.
  *Code:* `Issue#enqueue_self_if_became_auto_pick_eligible`,
  `Issue#auto_pick_create_pr_admission_hold`,
  `AgentRuns::AutoPickCreatePrRetryPolicy`,
  `RetryFailedAutoPickCreatePrJob`, `Issues::EnqueueEligible`,
  `AgentRuns::RecheckIssueEligibility#produced_work_replacement?`.
  *Test:* `spec/models/issue_spec.rb`,
  `spec/services/agent_runs/auto_pick_create_pr_retry_policy_spec.rb`,
  `spec/jobs/retry_failed_auto_pick_create_pr_job_spec.rb`,
  `spec/services/issues/enqueue_eligible_admission_hold_spec.rb`.

- [x] **EAGER-QUEUE-020** — When the periodic sweep encounters a held
  failed source-issue implementation with only historical runner output, Paid SHALL verify the repository, branch, PR history
  and owning workspace before admitting one linked recovery per issue failure
  window. Paid SHALL recheck the source and admission limits under the issue
  lock and verify the recovery at dequeue. Recorded or newly discovered work,
  unavailable evidence, another owner, a pause, a guardrail stop or exhausted
  allowance SHALL prevent replacement. When an inventory read fails transiently
  after claim, Paid SHALL release the claim and retain the queued recovery.
  Every held outcome SHALL record source identity, artifact evidence, recovery
  ownership and the missing capability or next action in orchestration audit and
  Inbox. Dashboard eligibility SHALL distinguish this hold from runnable unseeded
  work. Retained or pushed work SHALL remain owned by its producer; absence SHALL
  never be inferred from expiry or unavailable inventory. Historical execution,
  failure counters and source status SHALL remain unchanged.
  *Code:* `AgentRuns::ProducedWorkRecovery`, `Issues::EnqueueEligible`,
  `AgentRuns::RecheckIssueEligibility`, `Issues::RecordProducedWorkHold`,
  `Dashboard::ProducedWorkHolds`.
  *Test:* `spec/services/issues/bulk_enqueue_eligible_produced_work_recovery_spec.rb`,
  `spec/services/issues/enqueue_eligible_recovery_concurrency_spec.rb`,
  `spec/services/dashboard/eligibility_breakdown_spec.rb`.

## Failed-run retry cap

- [x] **EAGER-QUEUE-010** — When the number of consecutive failed or
  no-output auto-picked runs for one issue and goal reaches the project's
  effective issue retry cap, the issue SHALL enter retry-limited abandonment
  instead of scheduling another automatic run, even when each runner attempt
  succeeded or runs for another goal completed between failures. Clearing
  retry abandonment SHALL reset this failure window. For `create_pr`, a
  successful runner attempt SHALL not clear abandonment before PR publication
  completes; a completed PR run SHALL clear it.
  *Code:* `Issue#enqueue_self_if_became_auto_pick_eligible`,
  `RunAgentActivity#clear_issue_runner_retry_abandonment`, `AgentRun#complete!`.
  *Test:* `spec/models/issue_spec.rb`, `spec/models/agent_run_spec.rb`.

## Duplicate-PR prevention

- [x] **EAGER-QUEUE-009** — When a project issue has a `create_pr` run that
  recorded a `pull_request_number`, the system SHALL exclude that issue from
  queue seeding and dequeue eligibility while a synced PR in the same project
  with that number and canonical GitHub URL is open or merged, regardless of
  elapsed time, a missing
  `parent_issue_id`, or the run's terminal status — a run that fails or is
  cancelled after publishing still counts, because the recorded number, not
  the terminal status, is the produced-PR evidence. The exclusion SHALL lift
  immediately when the synced PR is authoritatively closed unmerged. A
  missing PR row is protected for `PR_SYNC_GRACE_PERIOD` (armed by the
  `completed_at` every terminal transition stamps) and then triggers
  reconciliation rather than being treated as proof that a second PR may be
  created. Runs without a source issue SHALL NOT exclude unrelated issues
  from queue seeding or dequeue eligibility, even when their recorded PR is
  open or merged.
  *Code:* `Automation::Strategies::AutoPick::DefaultCandidateSource`,
  `Issue.open_paid_generated_pull_request_source_issue_ids`,
  `Issues::ReconcilePullRequestSource`.
  *Test:* `spec/services/automation/strategies/auto_pick/default_candidate_source_spec.rb`,
  `spec/services/issues/reconcile_pull_request_source_spec.rb`.

- [x] **EAGER-QUEUE-010** — Before an issue implementation run publishes a
  PR, the system SHALL serialize on the source issue and reject a new PR when
  an open implementation PR already exists for that source, even if the new
  run uses a different branch. After creating a PR, the originating run SHALL
  durably reserve its URL and number before releasing the source-issue lock,
  so concurrent branches can reconcile and discover it before terminal
  completion. Rejected work SHALL not be marked delivered by returning the
  existing PR URL. Reconciliation SHALL link a PR to a source only when all
  matching originating runs agree, and SHALL preserve a PR-follow-up run's
  original source relationship.
  *Code:* `Activities::CreatePullRequestActivity`,
  `Issues::ReconcilePullRequestSource`.
  *Test:* `spec/temporal/activities/create_pull_request_activity_spec.rb`,
  `spec/services/issues/reconcile_pull_request_source_spec.rb`.

- [x] **EAGER-QUEUE-011** — For a synthetic code-scanning issue specifically,
  a merged remediation PR SHALL exclude the issue from queue seeding and
  dequeue eligibility only until `SecurityAlerts::ProcessCodeScanningAlerts`
  next reconciles that alert — a merge alone SHALL NOT be treated as proof
  the alert is fixed. Every reconciliation pass over an alert still reported
  as open SHALL stamp `last_scanner_reconciled_at`, whether or not the
  issue's title/body/labels changed. Once that timestamp is at or after the
  most recent merged remediation PR's observed time, the exclusion SHALL
  lift so a still-open (recurrent) alert can be re-picked. An ordinary
  GitHub issue's merged-PR exclusion SHALL remain permanent, unaffected by
  this carve-out.
  *Code:* `Automation::Strategies::AutoPick::DefaultCandidateSource#merged_block_issue_ids`,
  `SecurityAlerts::ProcessCodeScanningAlerts`.
  *Test:* `spec/services/automation/strategies/auto_pick/default_candidate_source_spec.rb`,
  `spec/services/security_alerts/process_code_scanning_alerts_spec.rb`.

- [x] **EAGER-QUEUE-013** — After a remediation PR for a synthetic code-scanning
  issue merges, Paid SHALL retain a distinct remediation-attempt record and
  suppress automatic remediation while verification is awaiting, blocked, or
  has found the same finding still open. GitHub list-analyses responses (which
  carry `error`/`warning` and no `status` field) SHALL be normalized into
  succeeded, failed, malformed, or unavailable evidence — success SHALL NOT be
  inferred from HTTP 200 or aggregate result count, and error/warning detail
  plus branch/commit/configuration identity SHALL be retained as evidence.
  Evidence selection SHALL iterate newest-first over matching successful
  analyses on the target branch with the finding's tool/category, preferring
  the first whose analysis commit contains the merge commit over newer
  PR-branch, unrelated, error-bearing, or stale rerun entries so valid
  evidence is never hidden — taking only the newest entry would block on
  `behind` whenever GitHub receives a rerun for an older main SHA, and the
  blocked attempt would never be retried because `awaiting_attempts` excludes
  `verification_blocked`. When no matching successful analysis contains the
  merge, the closest related analysis SHALL be retained as blocked-attempt
  evidence. A matching analysis with the finding still open SHALL put the
  issue into manual review, not create another automatic fix run. Missing,
  failed, malformed, wrong-branch/configuration, or pre-merge analysis SHALL
  be blocked, never treated as resolution, and resolution SHALL never be
  derived from the merge alone or result counts. An upstream alert disposition,
  including dismissal, SHALL remain recorded and SHALL never transition an
  attempt to `verified_fixed`. An authoritative concluded disposition SHALL
  instead terminally record `upstream_resolved`, retaining its evidence without
  presenting it as scanner-verified attribution or retryable missing evidence.
  Alert timestamps are not scan-freshness evidence.
  *Code:* `CodeScanningRemediationAttempt`,
  `GithubClient#code_scanning_analyses`,
  `SecurityAlerts::VerifyMergedRemediationAttempts`,
  `SecurityAlerts::VerifyRemediationAttempt`,
  `Automation::Strategies::AutoPick::DefaultCandidateSource`.
  *Test:* `spec/services/github_client_spec.rb`,
  `spec/services/security_alerts/verify_merged_remediation_attempts_spec.rb`,
  `spec/services/security_alerts/verify_remediation_attempt_spec.rb`.

- [x] **EAGER-QUEUE-014** — When `SecurityAlerts::VerifyMergedRemediationAttempts`
  runs against a synthetic code-scanning issue whose latest attempt is
  `verification_blocked`, the verifier SHALL re-evaluate it against the freshly
  fetched analyses and SHALL treat the re-evaluation under the same evidence
  rules EAGER-QUEUE-013 requires for first-time verification: a matching
  post-merge analysis on the target branch that contains the merge commit.
  Each blocked attempt SHALL be revisited on every relevant scan or
  credential repair (worker restart, repeated polls, manual retry) without
  deleting or rewriting prior attempt history. A still-blocked attempt SHALL
  keep its previous status and append the latest evidence; a previously
  blocked attempt that now meets the rules SHALL transition to `verified_fixed`
  (alert closed) or `verification_failed` (alert still open), and only the
  latter SHALL move the source issue into `manual_review`. An explicit concluded
  upstream disposition SHALL end the retry loop as `upstream_resolved`; it is
  retained as history and is not scanner-verified remediation. A blocked attempt
  whose source issue was closed on GitHub or whose underlying PR has been
  unmerged SHALL be left as historical, not relaunched into a new fix run.
  *Code:* `SecurityAlerts::VerifyMergedRemediationAttempts`,
  `SecurityAlerts::VerifyRemediationAttempt`,
  `CodeScanningRemediationAttempt.retryable_block`,
  `CodeScanningRemediationAttempt.latest_per_issue`.
  *Test:* `spec/services/security_alerts/verify_merged_remediation_attempts_spec.rb`,
  `spec/models/code_scanning_remediation_attempt_spec.rb`.

- [x] **EAGER-QUEUE-015** — The auto-pick exclusion derived from a
  `code_scanning_remediation_attempts` row SHALL be governed by the latest
  attempt per issue, not by any earlier superseded attempt. A new merged
  remediation PR SHALL be permitted to record a fresh attempt whose status
  alone determines whether the issue is excluded; a prior
  `verification_failed` or `verification_blocked` row SHALL NOT keep the
  issue out of auto-pick once superseded. The duplicate-PR prevention
  guards (EAGER-QUEUE-009) remain authoritative — a freshly merged PR still
  excludes the issue until scanner reconciliation and verification clear it.
  *Code:* `Automation::Strategies::AutoPick::DefaultCandidateSource#code_scanning_verification_block_issue_ids`,
  `CodeScanningRemediationAttempt.latest_per_issue`.
  *Test:* `spec/services/automation/strategies/auto_pick/default_candidate_source_spec.rb`.

- [x] **EAGER-QUEUE-016** — When a project's latest attempt against a synthetic
  code-scanning issue is `verification_blocked` and the issue is not already
  in the manual_review lane (i.e. retryable evidence has not yet escalated),
  the system SHALL publish a non-blocking informational
  `code_scanning_verification_blocked` notification carrying the alert URL,
  linked PRs, blocked reason, the attempt's age, and the project's last
  successful scan timestamp so users can inspect verification status and
  evidence outside Action Required. Its recommendation SHALL describe only
  the recorded verification condition and automatic re-evaluation; it SHALL
  NOT recommend merging another fix or assert that a future scan will clear a
  fixed or dismissed upstream finding. The notification SHALL be re-issued
  (idempotent on
  `(source, subject)`) on every relevant scan so repeated polls and worker
  restarts keep the surfaced state current, and SHALL be auto-resolved when
  the attempt transitions to `verified_fixed`, `verification_failed`, or
  `upstream_resolved` (the latter is an authoritative upstream conclusion,
  not a scanner-verified Paid remediation; `verification_failed` moves the
  issue into the existing manual_review lane and provides the operator
  escalation). Persistent configuration failures (missing
  trusted GitHub usernames) and token permission errors (missing
  `code_scanning_alerts:read` scope) SHALL each publish a distinct blocking
  notification scoped to the project so the operator can resolve them; both
  SHALL be auto-resolved on the next successful scan. An explicit GitHub
  statement that repository code scanning is unavailable, disabled, or requires
  Advanced Security to be enabled SHALL disable only the code-scanning selection
  and resolve any stale permission notification; it SHALL NOT publish a
  token-permission notification.
  *Code:* `Notifications::Rules::CodeScanningVerificationBlocked`,
  `Notifications::Rules::CodeScanningConfigurationError`,
  `Notifications::Rules::CodeScanningPermissionsError`,
  `Activities::ScanSecurityAlertsActivity#sync_code_scanning_notifications`.
  *Test:* `spec/services/notifications/rules/code_scanning_verification_blocked_spec.rb`,
  `spec/services/notifications/rules/code_scanning_configuration_error_spec.rb`,
  `spec/services/notifications/rules/code_scanning_permissions_error_spec.rb`,
  `spec/temporal/activities/scan_security_alerts_activity_spec.rb`.

- [x] **EAGER-QUEUE-012** — An operator-invoked repair path SHALL exist to
  backfill a missing `parent_issue_id` link between an existing PR and its
  originating `create_pr` run, using the same run-first evidence ranking as
  `Issues::ReconcilePullRequestSource` (idempotent; a PR history with more
  than one distinct candidate source issue SHALL be reported, not guessed
  or auto-linked). After repairing links, any queued run the repair proves
  is now a duplicate SHALL be cancelled through the normal dequeue
  eligibility/cancellation path (`AgentRuns::RecheckIssueEligibility`)
  rather than left runnable.
  *Code:* `Issues::ReconcilePullRequestSource.candidate_source_issues`,
  `lib/tasks/issues.rake` (`issues:repair_pull_request_source_links`).
  *Test:* `spec/tasks/issues_rake_spec.rb`.

## Capacity remains the single gate

- [x] **EAGER-QUEUE-019** — Disabling Auto-Pick SHALL continue to prevent
  unrelated issue discovery. It SHALL not revoke a prior manual source-issue
  implementation lineage, which is governed by MANUAL-RUN-RETRY-010 and never
  enters the eager queue.

- [x] **EAGER-QUEUE-008** — Eager seeding SHALL NOT itself limit concurrency
  or PR attention; `max_concurrent_runs` (with tenant guardrail) SHALL be
  the single capacity gate, and `AgentRun::QUEUE_ORDER` with its project/user
  fair-stride keys SHALL decide dispatch order unchanged by queue depth.
  *Code:* `ProcessRunQueueJob`, `AgentRun::QUEUE_ORDER`,
  `Capacity::RunAdmission`.
  *Test:* `spec/jobs/process_run_queue_job_spec.rb`.
