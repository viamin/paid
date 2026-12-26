# EARS Specs: Time-Limit Recovery Authorization

> Testable claims for a project owner's bounded fresh attempt on an issue
> implementation stopped by the `time_limit` guardrail (#6532). Status
> markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r TIME-LIMIT-RECOVERY-001`).

## Authorization and allowance

- [x] **TIME-LIMIT-RECOVERY-001** — A project owner (account role `:owner`)
  SHALL be able to request exactly one fresh attempt for an issue
  implementation whose latest `create_pr` run stopped with
  `guardrail_violation_type: "time_limit"`, through
  `AgentRuns::GrantTimeLimitRecovery.call(issue:, agent_run:, actor:)` and the
  `grant_time_limit_recovery` controller action, gated by
  `AgentRunPolicy#grant_time_limit_recovery?`. A non-owner request SHALL be
  refused with reason `not_authorized`, re-checked inside the service even
  when a stale page bypasses the controller's own Pundit check.
  *Code:* `AgentRuns::GrantTimeLimitRecovery#authorized?`,
  `AgentRunPolicy#grant_time_limit_recovery?`,
  `Projects::AgentRunsController#grant_time_limit_recovery`.
  *Test:* `spec/services/agent_runs/grant_time_limit_recovery_spec.rb`,
  `spec/requests/agent_runs_spec.rb`.

- [x] **TIME-LIMIT-RECOVERY-002** — At most one `granted`
  `TimeLimitRecoveryGrant` SHALL ever exist for a given issue (enforced by
  `AgentRuns::GrantTimeLimitRecovery#allowance_exhausted?` and the partial
  unique index `index_time_limit_recovery_grants_one_per_issue`). A second
  request after a grant — including one caused by a later timeout on the
  granted successor, a worker restart, a stale duplicate request, or a
  concurrent call racing under `issue.with_lock` — SHALL be refused with
  reason `allowance_exhausted` and SHALL NOT create another successor run or
  reset the exhausted allowance.
  *Code:* `AgentRuns::GrantTimeLimitRecovery#allowance_exhausted?`,
  `db/migrate/20261225230000_create_time_limit_recovery_grants.rb`.
  *Test:* `spec/services/agent_runs/grant_time_limit_recovery_spec.rb`,
  `spec/models/time_limit_recovery_grant_spec.rb`.

## Eligibility checks

- [x] **TIME-LIMIT-RECOVERY-003** — Before granting, the service SHALL
  verify, in order: the authorized run is the issue's latest eligible
  `time_limit`-stopped `create_pr` run (else `no_time_limit_stop`); no other
  run for the issue is in
  `AgentRun::DEDUP_BLOCKING_STATUSES` (else `existing_active_run`); the
  project, its account, or the issue is not paused and the project is not
  scheduler/quality-paused (else `explicit_stop`); and
  `CostBudgets::Check.call(project)` allows the run (else
  `cost_budget_exhausted`). These checks and their refusal reasons SHALL
  match `AgentRuns::ManualIssueCreatePrRetryPolicy`'s equivalent guards so the
  two authorization paths agree on ownership, pause, and budget state.
  *Code:* `AgentRuns::GrantTimeLimitRecovery#existing_active_run?`,
  `#explicit_stop?`, `#cost_budget_allows?`.
  *Test:* `spec/services/agent_runs/grant_time_limit_recovery_spec.rb`.

- [x] **TIME-LIMIT-RECOVERY-004** — Only a verified absence of recoverable
  work (`AgentRun#implementation_work_produced?` false) SHALL permit a fresh
  attempt. When it is true because the run's workspace is still retained and
  not yet confirmed empty (`AgentRun#failed_workspace_retained?`), the
  service SHALL refuse with `inventory_unavailable` — an unavailable
  inventory blocks the grant rather than being treated as verified absence.
  When it is true because a commit, pull request, created issue, or
  observable execution was recorded, the service SHALL refuse with
  `recoverable_work_present` so the issue's existing recoverable-work
  recovery path is used instead of a blind replacement.
  *Code:* `AgentRuns::GrantTimeLimitRecovery#work_produced_reason`,
  `AgentRun#implementation_work_produced?`, `AgentRun#failed_workspace_retained?`.
  *Test:* `spec/services/agent_runs/grant_time_limit_recovery_spec.rb`.

## Grant record and successor

- [x] **TIME-LIMIT-RECOVERY-005** — Every decision, granted or refused,
  SHALL persist one `TimeLimitRecoveryGrant` row recording the source
  (`granted_by`), the inspected evidence (workspace retention, commit/PR/
  issue numbers, active-owner and budget disposition at decision time), the
  grant or refusal reason, and — only when granted — the `successor_agent_run`.
  A granted row SHALL require a `successor_agent_run`; a refused row SHALL
  require a `reason`.
  *Code:* `TimeLimitRecoveryGrant`,
  `AgentRuns::GrantTimeLimitRecovery#evidence_for`.
  *Test:* `spec/models/time_limit_recovery_grant_spec.rb`,
  `spec/services/agent_runs/grant_time_limit_recovery_spec.rb`.

- [x] **TIME-LIMIT-RECOVERY-006** — On grant, the service SHALL create a
  successor `AgentRun` carrying the original run's `project`, `issue`,
  `runner`, `agent_type`, `custom_prompt`, `plan_doc_source`, `goal`,
  `priority_tier`, `review_depth_snapshot`, maintenance context, and
  `source_pull_request_number` forward, merge the existing manual-retry
  lineage metadata keys plus `"time_limit_recovery_authorization" => true`
  into `external_metadata`, and mark the original run `"retried"` via
  `AgentRun#retry!`. The successor's per-run time limit and the project's
  cumulative issue, provider, and cost limits SHALL be left unmodified —
  this service only ever reads those limits, never resets or raises them.
  *Code:* `AgentRuns::GrantTimeLimitRecovery#create_successor!`, `#grant!`.
  *Test:* `spec/services/agent_runs/grant_time_limit_recovery_spec.rb`.

## Visibility

- [x] **TIME-LIMIT-RECOVERY-007** — The agent run page SHALL display, for a
  `time_limit`-stopped finished run with an issue, the remaining allowance
  (1 or 0), every recorded `TimeLimitRecoveryGrant` decision for the issue,
  and — only to an actor for whom `AgentRunPolicy#grant_time_limit_recovery?`
  is true and the allowance remains — the action to request a grant.
  *Code:* `app/views/projects/agent_runs/show.html.erb`.
  *Test:* `spec/requests/agent_runs_spec.rb`.
