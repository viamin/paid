# EARS Specs: Agent Run Retry Contract

> Testable claims for the shared retry contract and migration map across
> Paid's agent-run and agent-run-style attempt retry (and deliberate
> no-retry) paths (#4986). Status markers: `[x]` implemented ·
> `[ ]` active gap · `[D]` deferred. Each ID is a grep target across specs,
> tests, and code (`grep -r AGENT-RETRY-001`).
>
> This segment governs no runtime files. `[x]` specs below describe
> already-shipped behavior in the paths named by the policy matrix, cited
> here to make the shared contract's invariants grep-able from one place;
> they are not claims about new code added by this segment.

## Scope and non-goals

- [x] **AGENT-RETRY-001** — The system SHALL treat Temporal's per-activity
  retry policy (e.g. `AgentExecutionWorkflow::RUN_AGENT_RETRY_POLICY`) as an
  infrastructure-level re-invocation inside one logical attempt, not as an
  attempt boundary this contract governs — application errors raised
  inside an activity SHALL remain `non_retryable` there, and this
  contract's scope SHALL begin only once that policy's retries are
  exhausted and `MarkAgentRunFailedActivity` runs.
  *Code:* `app/temporal/workflows/agent_execution_workflow.rb`.

- [x] **AGENT-RETRY-002** — The system SHALL NOT provide a universal
  "replay this `AgentRun`" operation; each retry-shaped path SHALL retain
  its own eligibility predicate, input snapshot, side-effect check, and
  dispatch rule rather than delegate them to a shared replay method.
  *Code:* absence verified by inspection — no `AgentRun#replay!` or
  equivalent universal replay method exists as of this spec.

## Identity and attempt lineage

- [x] **AGENT-RETRY-003** — Where an existing identity record already
  captures attempt lineage for a retry-shaped path, the system SHALL reuse
  it rather than introduce new persisted state for that path.
  *Code:* `AgentRun::MANUAL_RETRY_ATTEMPT_METADATA_KEY`,
  `AppleVerificationAttempt#retry_of_attempt_id`
  (`db/migrate/20260921005044_add_retry_of_attempt_to_apple_verification_attempts.rb`),
  `Issue#consecutive_auto_pick_failure_count`,
  `AgentRun#stale_requeue_count`.

## Durable decision reasons

- [x] **AGENT-RETRY-004** — When a retry-shaped path claims, defers, or
  refuses another attempt, it SHALL record a durable decision reason
  (`OrchestrationDecision`, or an equivalent durable audit event for a
  path that uses its own evidence record) including enough signals and
  result data to reconstruct why, so an operator can trace a superseded
  attempt to its replacement (or to its terminal refusal) after the fact.
  *Code:* `app/models/orchestration_decision.rb`,
  `AgentRun#retry!` / `AgentRun#log_orchestration_decision`.

## Cross-cutting safety requirements

- [x] **AGENT-RETRY-005** — Duplicate jobs: the system SHALL re-check
  attempt eligibility under a row lock immediately before claiming another
  attempt, not only at schedule time, so a duplicated or re-delivered
  delayed job cannot double-claim the same logical operation.
  *Code:* `RetryableAttempts::RetryAttempt#claim`,
  `RetryTimedOutIssueGoalJob#perform`,
  `StaleRunDetectorJob#recover_rate_limited_run`,
  `PartialCloseouts::RetryAcceptanceAudit` (locked re-assess under the
  issue lock; `AcceptanceAuditRetryJob`'s GoodJob concurrency key
  discards duplicate enqueues).

- [x] **AGENT-RETRY-006** — Concurrent schedulers: the claim SHALL be a
  single atomic transaction keyed off a unique index or row lock, and a
  losing concurrent claim SHALL recognize its specific conflict and
  resolve to a no-op rather than an unhandled error.
  *Code:* `idx_agent_runs_unique_active_lid_planning` handling in
  `RetryableAttempts::RetryAttempt#claim` via
  `AgentRuns::ManualRunRetryPolicy#duplicate_active_run_conflict?`,
  `idx_agent_runs_unique_active_issue` /
  `idx_agent_runs_unique_active_pr` handling in
  `RetryTimedOutIssueGoalJob`'s `RecordNotUnique` rescue,
  `idx_apple_attempts_one_active_per_run`,
  `index_issue_continuation_requests_open_per_issue` and the issue row
  lock in `PartialCloseouts::RetryAcceptanceAudit`.

- [x] **AGENT-RETRY-007** — State changes during backoff: eligibility
  SHALL be re-evaluated against current state at claim time, never trusted
  from schedule time, so a toggle flipped, a sibling run claiming the
  identity's slot, or the run already being retried during the backoff
  window is visible to the claim.
  *Code:* `RetryableAttempts::RetryAttempt#claim` for manual runs and Apple
  verification; same locked
  re-checks as AGENT-RETRY-005 for the other paths.

- [x] **AGENT-RETRY-008** — Partial external work: an attempt that already
  produced an observable side effect SHALL NOT be blindly retried; the
  side-effect check SHALL be a precondition independent of terminal
  status, never inferred from status alone.
  *Code:* `AgentRun#no_observable_work?`,
  `idx_apple_attempts_one_active_per_run` plus
  `AppleVerificationAttempt#retry_of_attempt_id` binding a retry to one
  specific terminal source rather than "the latest failure."

- [x] **AGENT-RETRY-009** — Exhausted budgets: every retry-shaped path
  SHALL enforce a bounded, per-logical-operation attempt counter with a
  terminal, durably visible stop; none SHALL retry unboundedly.
  *Code:* `AgentRun::MAX_MANUAL_RETRY_ATTEMPTS`,
  `RetryTimedOutIssueGoalJob::MAX_RETRIES`,
  `AgentRun::MAX_RATE_LIMIT_REQUEUES`, Apple verification's retry limit
  and queue-depth cap, acceptance audit's project-configured per-digest cap (default five)
  (`Project#effective_acceptance_audit_max_attempts`,
  `AgentRuns::AcceptanceAuditRetryPolicy#maximum_attempts`).

- [x] **AGENT-RETRY-010** — Restart recovery: recovery SHALL re-derive
  state from durable rows rather than in-memory job state, so a process
  restart between claim and dispatch resolves unambiguously to "not yet
  attempted" or "already attempted."
  *Code:* `AgentRun` status column plus `OrchestrationDecision`,
  `AppleVerificationAttempt` status plus external-resource-ledger
  reconciliation (APPLE-WORKER-010).

## Explicit operator-triggered policies preserved

- [x] **AGENT-RETRY-011** — The contract SHALL preserve `bootstrap_readiness`
  as a non-retry, operator-triggered-only policy. No adoption of the
  shared interface shape by any path SHALL silently expand
  `bootstrap_readiness` (or any other explicitly operator-gated goal) to
  automatic retry.
  *Code:* `AgentRun#bootstrap_readiness_goal?` exclusion inside
  `AgentRuns::ManualRunRetryPolicy#assess`
  (PROJECT-READINESS-007).

## Migration map and first slice

- [x] **AGENT-RETRY-012** — The policy matrix SHALL name, for every
  retry-shaped path in scope (manual issue-less runs, timed-out
  `create_issue`, auto-picked `create_pr`/`analyze_issue`, in-place
  rate-limit recovery, Temporal activity recovery, acceptance audits, and
  Apple verification attempts), its owner, identity, existing retry
  behavior, stop conditions, and migration slice.
  *Doc:* this segment's design, "Policy matrix" section.

- [x] **AGENT-RETRY-013** — The first implementation slice of the shared
  contract SHALL be the existing issue-less manual-run retry path,
  adopted as the reference implementation with no runtime behavior change.
  *Code:* `app/temporal/activities/mark_agent_run_failed_activity.rb`,
  `app/jobs/retry_failed_manual_run_job.rb` (both unchanged by this
  segment — adoption is a documentation cross-reference only).

- [x] **AGENT-RETRY-014** — A timed-out `create_issue` run SHALL use the
  shared locked-claim mechanism through a timeout-specific policy which admits
  only terminal timeout runs, retains the existing three-replacement budget,
  copied inputs and manual scheduling priority, and records its replacement,
  active-sibling, or exhausted-budget decision through `OrchestrationDecision`.
  *Code:* `AgentRuns::TimeoutIssueGoalRetryPolicy`,
  `RetryTimedOutIssueGoalJob`.

- [x] **AGENT-RETRY-015** — A new issue-less `create_issue` request SHALL
  receive a UUID logical-operation key before validation, and its timed-out
  replacements SHALL carry that key and an attempt number. Subsequent
  replacements SHALL use that lineage rather than equal goal parameters or
  prompt text to determine the retry budget. A legacy terminal run without
  that lineage SHALL use the former identity/parameter count only when
  establishing the first keyed replacement, which receives the
  `agent-run:<id>` fallback key.
  *Code:* `AgentRuns::TimeoutIssueGoalRetryPolicy`.

- [x] **AGENT-RETRY-016** — Where a later acceptance-audit adapter is
  built (tracked as separate, in-progress work), it SHALL keep
  `(issue_id, closeout_evidence_digest)` as the logical identity and add an
  attempt-lineage dimension beneath it so more than one execution attempt
  can occur under one evidence digest, and it SHALL classify an audit
  failure as infrastructure or deterministic before counting it against
  any attempt budget.
  *Built by the separate audit-recovery work (#4991 bounded the budget;
  #4992 migrated the claim to this contract).* The logical identity stays
  the issue plus the source revision recorded on the acceptance-audit
  continuation request; each execution attempt is one continuation request
  and run, with lineage carried on
  `AgentRun::ACCEPTANCE_AUDIT_RETRY_ATTEMPT_METADATA_KEY` /
  `ACCEPTANCE_AUDIT_RETRY_PARENT_METADATA_KEY`.
  `PartialCloseouts::AcceptanceAuditFailure` classifies
  infrastructure/transient unavailability separately from substantive
  assessment, cancellation, authentication/configuration, rate-limit
  recovery, and budget exhaustion before any attempt counts.
  *Code:* `app/services/agent_runs/acceptance_audit_retry_policy.rb`,
  `app/services/partial_closeouts/acceptance_audit_failure.rb`,
  `app/services/partial_closeouts/retry_acceptance_audit.rb`,
  `app/jobs/acceptance_audit_retry_job.rb`.
  *Test:* `spec/services/agent_runs/acceptance_audit_retry_policy_spec.rb`,
  `spec/services/partial_closeouts/acceptance_audit_failure_spec.rb`,
  `spec/services/partial_closeouts/retry_acceptance_audit_spec.rb`,
  `spec/jobs/acceptance_audit_retry_job_spec.rb`.
  *Spec:* PARTIAL-CLOSEOUT-056 in
  `docs/intent/partial-closeout-recovery/`.

- [x] **AGENT-RETRY-017** — When an issue-attached, auto-picked `create_pr`
  attempt fails before producing implementation work, the system SHALL use
  the shared retry decision and locked claim mechanism to re-enter the
  issue-owned Auto-Pick path. The issue SHALL remain the owner of retry
  budget, delay, abandonment reset, and normal eligibility/admission checks;
  a recoverable in-place rate limit, a produced PR or pushed revision, and
  partial-closeout follow-up work SHALL not be converted into a fresh
  implementation attempt. Repeated callbacks or delayed-job delivery SHALL
  claim at most one successor and record an inspectable reason for every
  applied or refused decision. Canonical issue admission
  (`Issues::EnqueueEligible` — sweeps, delayed re-enqueues, sync-driven
  seeding) SHALL honor the same produced-work and rate-limit-recovery
  refusals recorded for the issue's latest failed auto-picked `create_pr`
  run within the current authorized reset window, so no admission path can
  route around a refused shared decision (#4989 acceptance bypass). A
  retryable partial-closeout reconciliation that retained assessment gaps
  SHALL instead return to normal eligibility, which verifies the current
  assessment before admitting its continuation.
  *Code:* `AgentRuns::AutoPickCreatePrRetryPolicy`,
  `RetryFailedAutoPickCreatePrJob`, `RetryableAttempts::RetryAttempt`,
  `Issue#auto_pick_create_pr_admission_hold`, `Issues::EnqueueEligible`.
  *Test:* `spec/services/agent_runs/auto_pick_create_pr_retry_policy_spec.rb`,
  `spec/jobs/retry_failed_auto_pick_create_pr_job_spec.rb`,
  `spec/services/issues/enqueue_eligible_admission_hold_spec.rb`.

- [x] **AGENT-RETRY-018** — Apple verification retries SHALL use the shared
  row-lock, reassessment, and successor-claim mechanics without requiring an
  attempt to be an `AgentRun`. `retry_of_attempt_id` SHALL remain the sole
  persisted Apple retry lineage; retry limit, queue, per-agent-run admission,
  failure classification, source binding, and VM lifecycle policy remain
  owned by `AppleVerificationAttempts::RetryPolicy` and its lifecycle
  services.
  *Tests:* `spec/services/apple_verification_attempts/retry_monitor_spec.rb`,
  `spec/services/apple_verification_attempts/rerun_concurrency_spec.rb`.
  *Code:* `RetryableAttempts::RetryAttempt`,
  `AppleVerificationAttempts::RetryPolicy`.

- [x] **AGENT-RETRY-019** — A manual source-issue `create_pr` failure MAY
  consume only remaining manual lineage allowance through a locked shared claim
  when no observable work or execution-budget exhaustion exists. It preserves
  manual authority without Auto-Pick discovery and records recommendation,
  claim, completion, and refusal as distinct audit states. A pending
  `FailureClassification` is a recommendation only; its
  `coordination_failure_recovery` decision SHALL be recorded as `noop` until a
  retry scheduler records a distinct scheduled, claimed, completed, or refused
  execution decision.
  *Code:* `AgentRuns::ManualIssueCreatePrRetryPolicy`,
  `RetryFailedManualIssueCreatePrJob`.
  At every issue-attached successor or replacement admission boundary, a
  queued, running, paused, waiting-recovery, or parked `rate_limited` owner
  for any goal SHALL block admission through
  `AgentRun::DEDUP_BLOCKING_STATUSES`; the boundary SHALL preserve that
  owner's status, recovery deadline, authority, and budget. Terminal owners
  SHALL release the identity for ordinary later admission. A different-goal
  owner SHALL NOT consume or supersede the refused source's retry lineage.

- [x] **AGENT-RETRY-020** — When automatic source-issue admission finds
  preserved implementation work, Paid SHALL prevent a replacement and
  surface the original run and its recovery action in the Inbox. Repeated
  observations SHALL reuse the same notification. A held issue SHALL NOT
  prevent selection of other work. When a source-closure schedule is overdue
  beyond its grace period with no live claim or pending job, Paid SHALL
  reconcile the marker without spending an attempt and surface the blocked
  recovery if it cannot resume. When repeated capacity or host denials
  exhaust the deferral allowance, Paid SHALL park the original run for
  explicit resumption. A paused PR or withdrawn phase SHALL expose the
  action needed to resume. These run recovery actions SHALL remain visible
  in the default Inbox even when Operations automation is disabled. An
  unanswered Inbox item MAY remain paused.
  An expired schedule SHALL be checked against the current delivery under
  lock. A delayed operator request SHALL NOT adopt a newer observation
  than the one it authorized. A run paused for admission SHALL remain
  parked until explicitly resumed, even if a stale detector already
  selected it. Superseded Inbox actions SHALL NOT start duplicate coding.
  *Tests:* `spec/jobs/partial_closeout_projection_reconciliation_sweep_job_spec.rb`,
  `spec/temporal/activities/queue_agent_run_activity_spec.rb`,
  `spec/services/agent_runs/recheck_issue_eligibility_spec.rb`,
  `spec/jobs/process_run_queue_job_spec.rb`.
