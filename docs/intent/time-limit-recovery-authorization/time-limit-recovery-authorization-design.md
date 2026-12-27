---
parent: PAID
prefix: TIME-LIMIT-RECOVERY
---

# Low-Level Design: Time-Limit Recovery Authorization

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment covers a project owner's optional, standing authorization for one
> bounded fresh attempt on an issue implementation that stopped on the
> per-run `time_limit` guardrail (#6532). It is the explicit-authority
> counterpart to `manual-run-retry` (#5332): that segment's
> `ManualIssueCreatePrRetryPolicy` already refuses any run with a recorded
> `guardrail_violation_type` outright
> (`execution_budget_exhausted?`), by design — "Guardrail, time, token, and
> cost exhaustion never reset a budget, deadline, or counter; when no
> allowance remains, a new operator decision is required." This segment is
> that operator decision, made inspectable and bounded instead of an ad hoc
> console edit.

## Problem

A `create_pr` run that exceeds its configured execution time limit is marked
`timeout` with `guardrail_violation_type: "time_limit"`
(`Guardrails::ViolationHandler`). `ManualIssueCreatePrRetryPolicy#assess`
refuses to schedule or claim a retry for any run with a guardrail violation
present, regardless of cause — correctly, because blindly retrying a run that
actually produced a PR or pushed commits would duplicate work. But when the
timeout happened before any such artifact existed, the issue is stuck: no
automatic path will ever retry it, and the existing ungated manual `#retry`
controller action (`AgentRunPolicy#retry?`, open to any `run_agent?` actor)
does not check for recoverable work at all, risking exactly the duplicate the
guardrail exists to prevent.

On 2026-12-25 an operator manually inspected workspaces, branches, commits,
pull requests, ownership, and budgets for eight stopped issues
(#6286, #5324, #5333, #6177, #6259, #6302, #6309, #6003) and authorized one
fresh attempt for each. This segment turns that ad hoc, per-issue console
judgment into a bounded, auditable, owner-triggered capability.

## Shape

`AgentRuns::GrantTimeLimitRecovery.call(issue:, agent_run:, actor:)` is the only entry
point. It runs entirely under `issue.with_lock`, so a concurrent call (two
browser tabs, a retried request) cannot double-grant, and nothing else in the
system calls it — no `MarkAgentRunFailedActivity` hook, no stale-run sweep, no
webhook handler. A second timeout, a worker restart, or a duplicate request
can therefore never create a second allowance; only this explicit call,
re-authorized and re-checked every time, can.

### Guard order

1. **`not_authorized`** — `actor` must hold the account `:owner` role
   (`User#has_role?`). Checked again inside the service even though the
   controller already enforces `AgentRunPolicy#grant_time_limit_recovery?`,
   so a role revoked between page render and submission still refuses.
2. **`allowance_exhausted`** — `TimeLimitRecoveryGrant.granted.where(issue:)`
   must be empty. One granted row per issue, ever (enforced by both this
   check and a partial unique index as a concurrency backstop) — "one fresh
   attempt per issue implementation," not per stopped run.
3. **`no_time_limit_stop`** — the authorized run must be the issue's latest
   `create_pr` run in `AgentRun::FAILURE_STATUSES` with
   `guardrail_violation_type: "time_limit"`; a later attempt supersedes an
   older stop rather than silently substituting it for the authorized run.
4. **`existing_active_run`** — no other run for the issue may be in
   `AgentRun::DEDUP_BLOCKING_STATUSES`; another owner already holds the work.
5. **`explicit_stop`** — project pause, project/account scheduler pause,
   quality pause, or issue pause, mirroring
   `ManualIssueCreatePrRetryPolicy#paused?` exactly.
6. **`cost_budget_exhausted`** — `CostBudgets::Check.call(project)`, the same
   cumulative cost-budget gate every other recovery path uses; this
   authorization does not raise, reset, or bypass it.
7. **Artifact check** — `AgentRun#implementation_work_produced?`, the
   existing signal every sibling recovery policy
   (`ManualIssueCreatePrRetryPolicy`, `AutoPickCreatePrRetryPolicy`,
   `Issue#auto_pick_create_pr_admission_hold`) treats as authoritative. It
   already ORs a retained-but-uninspected workspace
   (`AgentRun#failed_workspace_retained?`) together with every confirmed
   artifact signal (commit SHA, PR number, created issue number, observable
   execution). This service reports the two cases under distinct refusal
   reasons:
   - **`inventory_unavailable`** — the workspace is still retained and has
     not been confirmed empty; absence of recoverable work is not yet
     verified, so no attempt is permitted. (#6398 will add an automated
     inspection outcome for this same signal; until then it blocks, and an
     operator inspects the retained workspace directly.)
     - **`recoverable_work_present`** — a commit, PR, created issue, or
     observable execution was positively found. The grant refuses, and the
     issue's existing recoverable-work paths (source-closure recovery,
     continuation) remain the way to resume that retained work — this
     segment never create a blind replacement for work that exists.
8. **Grant** — only once every guard above passes does the service create
   the successor `AgentRun` (same shape as
   `ManualIssueCreatePrRetryPolicy#create_successor!`: carries `runner`,
   `agent_type`, `custom_prompt`, `plan_doc_source`, `goal`, `priority_tier`,
   `review_depth_snapshot`, maintenance context, and
   `source_pull_request_number` forward; `external_metadata` merges the
   existing `MANUAL_RETRY_ATTEMPT_METADATA_KEY`/
   `MANUAL_RETRY_PARENT_METADATA_KEY` lineage keys plus
   `"time_limit_recovery_authorization" => true`), marks the original run
   `retried!`, and persists the `TimeLimitRecoveryGrant` row.

Nothing here changes the successor's per-run time limit (set by project/
provider configuration, untouched by this service) or any cumulative issue,
provider, or cost counter — the service only ever reads those, never resets
them.

## Record

Every decision with an authenticated actor — granted or refused — persists one
`TimeLimitRecoveryGrant` row:
`issue`, the inspected `agent_run` (nil only for `not_authorized` and
`allowance_exhausted`, which short-circuit before a target run is resolved),
`granted_by` (the actor), `status` (`granted`/`refused`), `reason` (refusal
code, blank when granted), `successor_agent_run` (set only when granted), and
`evidence` (a jsonb snapshot: workspace retention, commit/PR/issue numbers,
active-owner and budget disposition at decision time). This is the "source,
inspected evidence, grant, successor, and refusal reasons" record the
acceptance criteria require, and the basis for the scope/spend/remaining-
allowance display on the agent run page (`app/views/projects/agent_runs/show.html.erb`).
An invocation without an actor is refused as `not_authorized` without a row:
the required `granted_by` provenance cannot be truthfully recorded.

## Authorization boundary

`AgentRunPolicy#grant_time_limit_recovery?` requires the account `:owner`
role — narrower than the ordinary `#retry` action's `run_agent?` (owner,
admin, or member), because this capability deliberately overrides the
guardrail refusal `ManualIssueCreatePrRetryPolicy` and the ordinary `#retry`
action leave in place. This does not loosen or replace #5332's manual-run
authorization boundary: it adds one narrowly-scoped owner capability beside
it, gated by its own policy method, consuming its own one-per-issue
allowance, and touching no other project automation.

## What this is not

- **Not automatic reconciliation.** #6398 owns adding a dedicated automatic
  outcome for the same `implementation_work_produced?`/workspace-retention
  signal to Auto-Pick's silent admission-hold starvation. This segment is the
  owner-triggered standing authorization for a `time_limit` stop specifically;
  it does not change `MarkAgentRunFailedActivity`, `ManualIssueCreatePrRetryPolicy`,
  or `Issue#auto_pick_create_pr_admission_hold`.
- **Not a change to the ordinary manual `#retry` action or `AgentRunPolicy#retry?`.**
  Both are untouched.
- **Not a project-wide toggle.** Unlike `Project#retry_failed_manual_runs`,
  there is no automation setting to disable; the only way to invoke this path
  is the explicit, one-shot, owner-authorized call.
