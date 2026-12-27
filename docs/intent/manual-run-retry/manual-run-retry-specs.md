# EARS Specs: Manual Run Retry (Issue-less)

> Testable claims for automatically retrying a failed manual agent run that
> carries no `issue_id` and no `source_pull_request_number` (#4222). Status
> markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r MANUAL-RUN-RETRY-001`).

## Scheduling

- [x] **MANUAL-RUN-RETRY-001** — When a manually-triggered agent run with no
  `issue_id` and no `source_pull_request_number` reaches a terminal status in
  `AgentRun::FAILURE_STATUSES` through `MarkAgentRunFailedActivity`, and the
  owning project has `retry_failed_manual_runs` enabled, the system SHALL
  schedule `RetryFailedManualRunJob` with a bounded exponential backoff delay
  (30s / 1m / 2m, capped at 5m) so the failure is retried automatically
  without human action, mirroring the issue-driven re-enqueue
  (EAGER-QUEUE-007) that has no effect on an issue-less run.
  *Code:* `Activities::MarkAgentRunFailedActivity#schedule_manual_run_retry_if_eligible`,
  `RetryFailedManualRunJob.retry_delay`.
  *Test:* `spec/temporal/activities/mark_agent_run_failed_activity_spec.rb`,
  `spec/jobs/retry_failed_manual_run_job_spec.rb`,
  `spec/services/agent_runs/manual_run_retry_policy_spec.rb`.

- [x] **MANUAL-RUN-RETRY-002** — The scheduling check SHALL NOT fire for a
  run that is attached to an issue, attached to a source pull request, not
  manually triggered, a `bootstrap_readiness` run (which requires a fresh
  operator trigger after failure under PROJECT-READINESS-007), or currently
  `recoverable_rate_limited?` (a
  `rate_limited` run with a recovery time, already owned by
  `StaleRunDetectorJob`'s in-place recovery) — avoiding a duplicate,
  competing retry path for state another mechanism already owns.
  *Code:* `Activities::MarkAgentRunFailedActivity#schedule_manual_run_retry_if_eligible`,
  `AgentRuns::ManualRunRetryPolicy#assess`.
  *Test:* `spec/temporal/activities/mark_agent_run_failed_activity_spec.rb`.

## Partial-work safety

- [x] **MANUAL-RUN-RETRY-003** — The system SHALL only schedule or claim a
  retry when the failed run produced no implementation work
  (`AgentRun#implementation_work_produced?`): no retained unpublished local
  commit, no published commit, no successful or timed-out persisted `main_agent`
  runner attempt with nonzero recorded output, no recorded
  `pull_request_number`, and no recorded `created_issue_number`. Smoke
  preflight and post-run commands SHALL NOT count as main-agent work. A run
  with any of those present SHALL stay terminally `failed` for an operator
  rather than risk a duplicate PR or issue from a blind retry.
  *Code:* `AgentRun#implementation_work_produced?`,
  `AgentRuns::ManualRunRetryPolicy#assess`.
  *Test:* `spec/models/agent_run_spec.rb`,
  `spec/temporal/activities/mark_agent_run_failed_activity_spec.rb`,
  `spec/jobs/retry_failed_manual_run_job_spec.rb`,
  `spec/services/agent_runs/manual_run_retry_policy_spec.rb`.

## Project-level toggle

- [x] **MANUAL-RUN-RETRY-004** — `Project#retry_failed_manual_runs` (boolean,
  default `true`) SHALL gate scheduling, and SHALL be exposed through
  `Project::AUTOMATION_SETTINGS` alongside the project's other automation
  toggles. Disabling it SHALL stop new retries from being scheduled without
  affecting any other automation setting.
  *Code:* `Project::AUTOMATION_SETTINGS`, `db/migrate/20261010054220_add_retry_failed_manual_runs_to_projects.rb`.
  *Test:* `spec/models/project_spec.rb`,
  `spec/temporal/activities/mark_agent_run_failed_activity_spec.rb`,
  `spec/jobs/retry_failed_manual_run_job_spec.rb`,
  `spec/services/agent_runs/manual_run_retry_policy_spec.rb`.

## Retry chain, cap, and re-check

- [x] **MANUAL-RUN-RETRY-005** — `RetryFailedManualRunJob#perform` SHALL
  re-check eligibility (including the project toggle and
  `implementation_work_produced?`) under a row lock before acting, since state may
  have changed between scheduling and the delayed job firing. On success it
  SHALL mark the original run `"retried"` (the same terminal status
  review-goal bookkeeping already uses for a superseded run) and create a
  new queued `AgentRun` carrying the original's `project`,
  `initiating_user`, `runner`, `agent_type`, `custom_prompt`,
  `plan_doc_source`, `goal`, and `external_metadata` (merged with
  retry-chain bookkeeping keys).
  `external_metadata` SHALL be carried forward (not reset) because
  `create_feature` derives its prompt from
  `external_metadata["feature_brief"]`. `plan_doc_source` SHALL be carried
  forward because a manually-started `lid_planning` run may fail before
  `ensure_lid_planning_prompt!` persists `custom_prompt`, leaving
  `plan_doc_source` as the only record of the operator-selected design
  document (LID-RUNS-005). The `retry!` orchestration decision SHALL be
  recorded with `result: { new_agent_run_id: ... }` so an operator can trace
  the chain from a superseded run to its replacement through
  `OrchestrationDecision` records, mirroring `RetryTimedOutIssueGoalJob`.
  *Code:* `RetryFailedManualRunJob#perform`, `RetryableAttempts::RetryAttempt#claim`,
  `AgentRuns::ManualRunRetryPolicy#build_successor!`.
  *Test:* `spec/jobs/retry_failed_manual_run_job_spec.rb`.

- [x] **MANUAL-RUN-RETRY-008** — When a delayed retry for a failed
  `lid_planning` run encounters `idx_agent_runs_unique_active_lid_planning`
  because an operator has started another active planning run during the
  backoff window, the retry mechanism SHALL record a skip reason
  without raising a terminal job failure. The retry transaction SHALL roll
  back, leaving the original run `failed` and the operator-started planning
  run active.
  *Code:* `RetryableAttempts::RetryAttempt#claim`,
  `AgentRuns::ManualRunRetryPolicy#duplicate_active_run_conflict?`.
  *Test:* `spec/jobs/retry_failed_manual_run_job_spec.rb`.

- [x] **MANUAL-RUN-RETRY-009** — The shared retry mechanism SHALL use the
  manual-run policy to make both scheduling and locked delayed-job admission
  decisions. Every applied retry, skipped retry, and exhausted retry budget
  SHALL record an inspectable `OrchestrationDecision` reason; duplicate job
  delivery or a scheduler restart SHALL create at most one successor without
  inferring retryability from free-form failure text.
  *Code:* `RetryableAttempts::RetryAttempt`, `AgentRuns::ManualRunRetryPolicy`.
  *Test:* `spec/jobs/retry_failed_manual_run_job_spec.rb`,
  `spec/temporal/activities/mark_agent_run_failed_activity_spec.rb`.

- [x] **MANUAL-RUN-RETRY-006** — The retry chain SHALL be bounded at
  `AgentRun::MAX_MANUAL_RETRY_ATTEMPTS` (3). The attempt number SHALL be
  tracked via `external_metadata[AgentRun::MANUAL_RETRY_ATTEMPT_METADATA_KEY]`
  on each minted run (absent/zero on an original, non-retry run, read
  through `AgentRun#manual_retry_attempt`), incremented by one per retry.
  Once the next attempt would exceed the cap, the scheduler SHALL NOT
  enqueue another `RetryFailedManualRunJob`, and the last attempt SHALL
  remain visible as `failed` on the agent runs page.
  *Code:* `AgentRun::MAX_MANUAL_RETRY_ATTEMPTS`, `AgentRun#manual_retry_attempt`,
  `Activities::MarkAgentRunFailedActivity#schedule_manual_run_retry_if_eligible`.
  *Test:* `spec/temporal/activities/mark_agent_run_failed_activity_spec.rb`,
  `spec/jobs/retry_failed_manual_run_job_spec.rb`,
  `spec/services/agent_runs/manual_run_retry_policy_spec.rb`.

## Regressions

- [x] **MANUAL-RUN-RETRY-007** — This feature SHALL NOT alter
  issue-attached retry behavior (`MarkAgentRunFailedActivity`'s
  `if agent_run.issue && ...` branch and EAGER-QUEUE-007) or
  `StaleRunDetectorJob`'s scope (unfinished statuses plus in-place
  `rate_limited` recovery).
  *Test:* `spec/temporal/activities/mark_agent_run_failed_activity_spec.rb`,
  `spec/jobs/stale_run_detector_job_spec.rb`,
  `spec/jobs/retry_timed_out_issue_goal_job_spec.rb`.

- [x] **MANUAL-RUN-RETRY-010** — When a manually authorized source-issue
  `create_pr` fails with no observable work while Auto-Pick is disabled, the
  system SHALL create at most one queued manual successor through the shared
  locked retry mechanism, retaining source, actor, runner, and bounded lineage
  without enabling unrelated discovery. It SHALL recheck source eligibility,
  trust, dependencies, active ownership, policy, opt-out, project and account
  scheduler pauses, other project or issue pauses, and the current hard-stop
  project cost budget. When a GitHub credential recovery automatically clears
  its project scheduler pause, the system SHALL re-evaluate eligible failed
  manual issue recovery without consuming lineage while paused. If the account
  scheduler is still paused, its later resume SHALL re-evaluate those deferred
  retries. Partial
  work, changed source, active issue ownership (including a rate-limited sibling
  with any goal that can resume in place), duplicate delivery, or execution
  budget exhaustion SHALL refuse blind replacement. The final eligibility
  recheck and successor insertion SHALL hold the issue admission lock shared
  with normal queue, Auto-Pick, controller and MCP creation; a refused recheck
  SHALL leave the failed lineage unconsumed. A different-goal owner SHALL NOT
  retire the failed implementation as retried. Classifications alone SHALL
  not be reported as execution; scheduling, locked claim, and refusal SHALL
  remain distinct inspectable decisions. A declined job enqueue SHALL record
  a refusal without reporting scheduling or consuming retry lineage.
  *Code:* `AgentRuns::ManualIssueCreatePrRetryPolicy`,
  `AgentRuns::RearmManualIssueRecovery`,
  `AgentRunsController#resume_scheduler`,
  `GithubTokens::AutoResumeProjects`,
  `RetryableAttempts::RetryAttempt#schedule`,
  `RetryFailedManualIssueCreatePrJob`, `Activities::QueueAgentRunActivity`,
  `Issues::EnqueueEligible`, `Tools::TriggerAgentRun`.
  *Test:* `spec/services/agent_runs/manual_issue_create_pr_retry_policy_spec.rb`,
  `spec/requests/agent_runs_spec.rb`,
  `spec/services/github_tokens/auto_resume_projects_spec.rb`,
  `spec/jobs/retry_failed_manual_issue_create_pr_job_spec.rb`,
  `spec/temporal/activities/queue_agent_run_activity_spec.rb`,
  `spec/services/issues/enqueue_eligible_spec.rb`,
  `spec/mcp/tools/trigger_agent_run_spec.rb`.
