---
parent: PAID
prefix: EAGER-QUEUE
---

# Low-Level Design: Eager Queue Seeding

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment covers how eligible issues become queued automatic runs (RDR-032)
> and the dequeue-time recheck that keeps the eagerly-seeded queue honest.
> The sibling `auto-pick-queue` segment covers the toggle lifecycle (enable /
> disable → cancel queued runs).

## Purpose

The dashboard queue preview was empty even when many issues were ready,
because auto-pick seeded conservatively — at most one run per project per
tick, gated by a PR-attention limit. Eager seeding flips that: create a
queued `AgentRun` for every eligible issue the moment it becomes eligible,
and let the scheduler decide what to *start*. This makes the queue preview
reflect the real backlog and makes `max_concurrent_runs` the single capacity
gate.

## Seeding services

- **`Issues::EnqueueEligible`** — the single-issue seeding path. It re-checks
  the issue against `DefaultCandidateSource.eligible_scope`, resolves the
  intended agent type, and `find_or_create_by!`s a queued automatic run
  against the unique-active-run index (`idx_agent_runs_unique_active_issue`),
  rescuing `RecordNotUnique` to return the existing run on a race. It still
  respects the canonical `auto_pick_enabled` switch and
  `Issues::AutoPickProjectGate` at call time so stale sync/retry work cannot
  recreate queued runs after the operator turns the feature off.
- **`Issues::BulkEnqueueEligible`** — iterates the eligible scope in batches
  (`find_each`) and delegates to `EnqueueEligible` per issue. No bulk SQL
  upsert; correctness and auditability over throughput. Its maintenance-page
  mode bounds candidates by immutable issue IDs and returns the last examined
  ID, so a continuation can re-read live eligibility without offset-pagination
  skips as runs are created or candidates change.

## Seeding triggers (reactive, not tick-based)

Seeding happens on issue-lifecycle events, not on a cron tick:

| Event | Path |
|---|---|
| Issue synced from GitHub (incremental) | `FetchIssuesActivity#seed_eligible_issues` → `EnqueueEligible` per issue |
| Full issue sync / project import | `FetchIssuesActivity` → `BulkEnqueueEligible`; `Project` import + `AutoPickQueueBackfillJob` |
| `auto_pick_enabled` toggled on | `Project#seed_eligible_issues` (`after_update_commit`) → `BulkEnqueueEligible` |
| Blocking issue closed | `Issue#enqueue_newly_unblocked_dependents` → `EnqueueEligible` per dependent |
| Periodic eligibility sweep | `AutoPickEligibilitySweepJob` → `BulkEnqueueEligible` |

The old one-run-per-project-per-tick `seed_auto_pick_queue` and the
PR-attention seeding limit (`max_auto_pick_open_prs` /
`deferred_by_pr_attention_limit?`) were removed: `max_concurrent_runs` is
the single concurrency control, and `AgentRun::QUEUE_ORDER` (with its
project/user fair-stride keys) decides dispatch order.

## Periodic eligibility sweep pages

`AutoPickEligibilitySweepJob` is a maintenance backstop, not a replacement for
the reactive triggers above. A sweep snapshots the highest eligible project ID
at cycle start and advances a durable Active Job cursor through bounded project
pages. The snapshot means projects added while a cycle is running wait for the
next cycle instead of extending the current one indefinitely; projects already
inside the snapshot therefore cannot starve.

For each selected project, the job snapshots the highest eligible issue ID and
uses `BulkEnqueueEligible`'s ID-bounded page mode. It records the last examined
issue ID in the continuation arguments. The next page always re-evaluates the
live eligibility scope and uses `id > cursor`, rather than an offset or the
priority ordering, so removing, queuing, or reprioritising an earlier candidate
cannot shift and skip a later candidate. A candidate that becomes eligible
behind the cursor is reconsidered on the next sweep cycle. The normal
single-issue eligibility recheck and unique active-run index remain the
idempotency authority.

A project page failure retains that project's prior issue cursor for one retry
in the next continuation while failures remain isolated from other projects.
If that retry also fails, the project is deferred to the next scheduled cycle
so one persistently failing project cannot keep the cycle or its concurrency
key alive forever. Continuations also retain the original project-page boundary
while pending projects finish, so completed projects are not swept twice. The
confidence-delivery and planning-hold reconcilers run only on the first issue
page for a project; later issue pages perform only bounded eligibility work.
Every page logs project and candidate counts, newly-enqueued runs, duration,
object allocations, and peak RSS for operational capacity review. On Linux, peak
RSS is the numeric `VmHWM` value in KiB, excluding its trailing `kB` unit;
when `/proc/self/status` is unavailable the metric remains explicitly absent
(#5217), rather than reporting a fabricated zero.

## Dequeue-time eligibility recheck

An issue can lose eligibility between seeding and the scheduler claiming the
run — a skip label added, a new blocking dependency, the issue closed, or the
scheduler paused. Paid's internal workflow state is not an eligibility guard.
`AgentRuns::RecheckIssueEligibility` re-checks only eagerly-seeded auto-pick
runs tied to an issue (manual runs, no-issue runs, and `review` goals are
excluded) at dequeue time via `DefaultCandidateSource.eligible_for_dequeue?`.
If the issue is no longer eligible it cancels the still-queued,
unclaimed run under a row lock (so a run claimed mid-check is not marked
cancelled), and the re-enqueue hooks re-seed it when it becomes eligible
again. `ProcessRunQueueJob` runs this recheck before capacity/Docker work so
ineligible runs do not consume expensive admission.

## Failed-run re-enqueue backoff

When a run finishes in `failed` state, the issue re-enters the queue via
`Issue#enqueue_self_if_became_auto_pick_eligible` →
`Issues::ReenqueueEligibleJob`. The wait uses Sidekiq's exponential backoff
curve (`Issue#auto_pick_reenqueue_delay`), with the retry attempt `n` taken
as the consecutive auto-pick failure count for the latest failed goal minus one
(floored at zero). A successful issue analysis cannot erase a failed PR
creation streak:

```ruby
delay = (n**4) + 15 + (rand(10) * (n + 1))
```

The same failure window reset that accompanies an operator's retry-abandonment
clear also starts a fresh backoff streak. Old failures do not impose a long
delay on a repaired issue.

### Produced-work hold on ordinary admission (#4989)

For a failed auto-picked `create_pr` source, the shared retry mechanism
(`AgentRuns::AutoPickCreatePrRetryPolicy` via
`Issue#schedule_failed_auto_pick_create_pr_retry`) is not the only route back
to a run: periodic eligibility sweeps (`AutoPickEligibilitySweepJob` /
`Issues::BulkEnqueueEligible`), delayed `Issues::ReenqueueEligibleJob`
delivery, and sync-driven seeding all call `Issues::EnqueueEligible`
directly. A produced-work refusal recorded by the shared policy therefore
cannot be the whole guard — ordinary admission once minted a fresh
implementation attempt for work the policy had just refused (the #4711
run-30353 → run-30371 bypass), duplicating observable main-agent work.

`Issue#auto_pick_create_pr_admission_hold` closes that route: when the
issue has a still-current failed `create_pr` producer, manual or automatic,
that produced implementation work (`AgentRun#implementation_work_produced?`
— a published or retained unpublished revision, a PR or issue side effect, or
observable main-agent execution), or an automatic producer is awaiting owned
in-place rate-limit recovery (`#recoverable_rate_limited?`),
`Issues::EnqueueEligible` refuses to seed a fresh `create_pr` run and logs
`enqueue_eligible.implementation_work_held`. The hold is bounded by the same
authorized operator reset window as the failure streak: a failure created
before `runner_retry_failure_window_reset_at` no longer holds admission, so
clearing retry abandonment re-arms ordinary admission cleanly. A failed
reconciliation that retains an assessment with gaps is a partial-closeout
re-audit, not a blind implementation retry: it bypasses this hold and returns
to normal eligibility, which verifies the assessment is current before a
continuation can be admitted. Explicitly
authorized continuations (`Issues::RequestContinuation`) mint their run
outside `Issues::EnqueueEligible` and are unaffected, `no_output` sources
and `analyze_issue` goals keep their existing paths, and manual runs never
pass through this admission.

### Reconcile produced-work holds

Recorded execution is historical evidence, not proof that a recoverable artifact
still exists. The periodic sweep reconciles held failed source implementations
through the existing recovery admission path. It records the source, artifact
observations, recovery owner and exact next action using orchestration decisions
and a blocking notification. Dashboard diagnostics distinguish these holds from
runnable, unseeded work without making remote reads during rendering.

A fresh implementation requires authoritative absence of recorded results, PRs,
created issues, the exact remote branch and its PR history, and every canonical
or retained workspace on the recorded owning backend. Expired retention is not
absence. Missing host capability, malformed inventory and provider errors remain
unavailable. Retained work stays with its producer: publication or workspace
continuation requires a supported recovery capability; where unavailable, the
notification names that missing capability instead of requesting replacement coding.

External reads occur outside the issue lock. Under the lock Paid rechecks the
source revision, current eligibility, ownership, pauses, guardrails and finite
budget. One linked recovery per failure window retains the original statuses,
execution evidence and counters. Earlier unresolved producers remain explicit
recovery owners. A newer active or successful implementation prevents an older
failure from authorizing replacement. Backoff and provider policy still apply.
The scheduler repeats inventory after claiming; unavailable evidence releases
the claim for another pass. This does not grant time-limit recovery authority.

### Dequeue checks

The dequeue-time companion
(`AgentRuns::RecheckIssueEligibility#produced_work_replacement?`) cancels a
queued automatic replacement that raced the hold before it starts, and its
cancellation reason distinguishes an in-place rate-limit recovery — whose
re-queue the parked producer owns — from preserved produced work that should
be published and reviewed. Both the hold and that cancellation are scoped to
source-issue replacement implementation: a `create_pr` run scoped to an
existing pull request (a set `source_pull_request_number`, or an issue row
that is itself a PR) is an ordinary PR repair with its own retry semantics,
never replacement coding, and the ordinary dequeue eligibility recheck
(EAGER-QUEUE-006) continues to apply only to eagerly-seeded auto-pick runs.

When the same goal reaches the effective issue retry cap, Paid parks the issue
in the retry-limited Inbox instead of scheduling another automatic attempt.
This covers failures after successful runner execution, such as a PR write
guard rejection, which the per-provider runner-attempt cap cannot count.
The issue's retry hold remains in place during a `create_pr` run until PR
publication completes; runner execution alone cannot release it.

First retries are nearly free (sub-minute), the curve keeps growing past the
old 4-hour ceiling, and `consecutive_auto_pick_failure_count` is bounded at
50 so the maximum delay saturates around ~72 days. State transitions that
are not `failed` (e.g. `analyzed → new`) re-enqueue immediately with no
delay.

## Duplicate-PR prevention (#3432, #4039)

`DefaultCandidateSource.eligible_scope` excludes an issue whose `create_pr`
run already recorded `pull_request_number`, unless the local, synced PR
`Issue` row proves that PR closed without merging. The recorded number —
not the run's terminal status — is the produced-PR evidence: a run whose
`complete!` fails after publishing (e.g. a completion-verification gate
raise) is marked `failed` by the workflow failure path while its PR lives
on, and must still block a re-pick that only the publication guard would
reject. This covers two related situations:

- **Synced open PR** — `Issue.open_pull_request_parent_issue_ids` already
  excludes issues with a synced, open, `parent_issue_id`-linked PR row.
- **Unsynced or not-yet-linked PR** — `pull_request_number` is persisted at
  publication, before terminal status
  (`CreatePullRequestActivity#reserve_pull_request!`), and every terminal
  transition stamps `completed_at`, but the local PR `Issue` row (and its
  `parent_issue_id` linkage) is written later by GitHub sync.
  `unsynced_pr_produced_issue_ids` closes that gap by excluding the issue
  directly from `AgentRun` state (completed, failed, or cancelled alike),
  bounded by `PR_SYNC_GRACE_PERIOD` (1 hour) so a PR row that never syncs —
  deleted branch, stale/wrong recorded PR number, sync backlog — does not
  strand the issue forever. This exclusion applies inside `base_scope`, so
  it protects every `paid_state` branch of `eligible_scope`, not only the
  `paid_state: "completed"` recovery branch — closing a race where
  `StaleRunDetectorJob#recover_orphaned_in_progress_issues` (or any other
  path) resets `paid_state` back to a pre-completion value after a PR was
  already opened.

A synced, closed-unmerged PR row always lifts the exclusion immediately
(no need to wait out the grace window), so legitimate replacement runs after
an abandoned or rejected PR are not delayed.

The originating run is also durable evidence when it agrees with a synced
PR row in the same project, whatever terminal status it reached: an open or
merged PR whose `github_number` matches that run's `pull_request_number`
blocks the run's source issue even if `parent_issue_id` was missing during a
prior sync. PR sync reconciles a missing link from this evidence only when
all matching runs resolve to one source issue; conflicting histories are
logged and left unchanged. A PR-scoped follow-up resolves through its
existing parent rather than linking the PR to itself. Closed-unmerged PRs
deliberately do not block recovery.

The originating-run exclusion requires both a source issue ID and a recorded
PR number. Runs without a source issue cannot block other issues; exclusion
subqueries must never return null issue IDs.

Before publishing, `CreatePullRequestActivity` locks the source issue and
checks this same durable open-PR association. It records the returned PR URL
and number on the originating run before releasing that lock, even though
terminal completion occurs later. A second branch reconciles this reservation
against GitHub and cannot turn the existing implementation PR into a
successful result: the duplicate activity stops non-retryably with the
existing PR identified in its reason.

## Code-scanning verification lifecycle (#4053)

Synthetic code-scanning issues (`Issue::SYNTHETIC_CODE_SCANNING_SOURCE`,
seeded by `SecurityAlerts::ProcessCodeScanningAlerts` from CodeQL alerts) walk
the same duplicate-PR-prevention guards above, with one deliberate exception:
a merged remediation PR does not permanently block the issue the way it does
for an ordinary GitHub issue. A merge is not proof the underlying alert is
fixed — the agent's patch might not actually close the CodeQL finding, or a
regression could reintroduce it. Only the scanner itself, on its next pass
over the live alert list, can say whether the alert is actually gone.

That scanner evidence is configuration-specific: verification selects only a
successful target-branch analysis with the finding's tool and category that
contains the merge commit. It never substitutes aggregate scan counts or an
analysis from another configuration. A GitHub dismissal closes upstream work
but remains a disposition, not `verified_fixed` evidence.

`Issue#last_scanner_reconciled_at` records when
`SecurityAlerts::ProcessCodeScanningAlerts` last reconciled a given alert
against the live scan results. Every pass over an alert still reported open
stamps this timestamp, whether or not the issue's title/body/labels changed
— a rescan that finds nothing new is still evidence the scanner looked.
`DefaultCandidateSource#merged_block_issue_ids` compares this timestamp
against the most recent merged remediation PR's observed time
(`Issue#updated_at` on the merged PR row, via either evidence path from
EAGER-QUEUE-009):

- **Not yet reconciled** (`last_scanner_reconciled_at` is `nil` or older than
  the merge) — the issue stays blocked, exactly like an ordinary issue,
  giving the next scheduled scan time to run before any re-pick is possible.
- **Reconciled since the merge** — the block lifts. If the scanner no longer
  reports the alert, `SecurityAlerts::ReconcileResolved` has already closed
  the issue (`github_state: "closed"`) via the ordinary GitHub-open-authority
  gate, so lifting this guard is moot. If the scanner still reports the
  alert open, the issue is genuinely recurrent and becomes eligible for a
  fresh remediation attempt.

Ordinary GitHub issues are unaffected: `merged_block_issue_ids` only relaxes
the exclusion for `SYNTHETIC_CODE_SCANNING_SOURCE` issues, so a merged
implementation PR keeps blocking a regular issue forever, as before.

### Verification recovery and concluded-disposition surfacing (#4152, #4177)

A merged remediation produces a `CodeScanningRemediationAttempt`. The first
`VerifyMergedRemediationAttempts` pass moves it through one of three
terminal/holding states:

- `verified_fixed` — scanner no longer reports the finding. The exclusion
  lifts the next time `merged_block_issue_ids` is evaluated.
- `verification_failed` — scanner still reports the same finding in a
  matching post-merge analysis. The source issue moves into
  `paid_state: "manual_review"`; the operator picks it up from the existing
  manual_review inbox lane.
- `verification_blocked` — evidence is missing, pending, on the wrong
  branch, configuration-mismatched, or otherwise insufficient to confirm
  resolution. The attempt keeps its previous status and the issue remains
  excluded, but the absence of a "current attempt governs eligibility"
  rule would silently strand it forever (#4152).
- `upstream_resolved` — an authoritative snapshot explicitly reports the
  finding as `fixed`, `dismissed`, or another concluded upstream disposition.
  The disposition and its reason remain in the attempt evidence, but this is
  not `verified_fixed`: GitHub's conclusion alone never attributes a fix to
  Paid's PR. It is terminal rather than retryable, so it neither requests a
  future scan nor leaves a verification-blocked notification behind. If the
  alert reopens, the existing attempt remains historical and a later merged
  remediation creates the new attempt that governs eligibility.

The recovery path is a continuation of the same evidence-checked verifier,
not a separate retry job:

- `VerifyMergedRemediationAttempts.retryable_attempts` selects both
  `awaiting_verification` and `verification_blocked` attempts so a worker
  restart, a repeated poll, or a repaired credential automatically picks
  blocked attempts back up. History is preserved — every blocked attempt is
  re-evaluated, never rewritten, and a still-blocked attempt keeps its prior
  status with the latest evidence appended.
- `CodeScanningRemediationAttempt.latest_per_issue` is the single source of
  truth for auto-pick eligibility. A new merged PR records a fresh attempt;
  a prior `verification_failed` or `verification_blocked` row whose PR is
  superseded SHALL NOT keep the issue out of auto-pick. This is the
  "current attempt governs eligibility" rule; the merged-PR
  duplicate-prevention guards remain the durable stop against a second
  concurrent fix PR (EAGER-QUEUE-009).
- `Notifications::Rules::CodeScanningVerificationBlocked` surfaces a
  retryable blocker only: alert URL, linked PRs, blocked reason, age, last
  successful scan, and a recommended next action. Persistent configuration
  failures (`ConfigurationError` from a missing trusted-username list) and
  permission errors (`CodeScanningPermissionsError`) each get their own
  project-scoped blocking notification so an operator can disambiguate a
  credential problem from a scanner verdict. All three auto-resolve on the
  next successful scan.

### Post-merge analysis evidence (#4147)

`SecurityAlerts::VerifyMergedRemediationAttempts` verifies a recorded attempt
against `GET /repos/{owner}/{repo}/code-scanning/analyses`. That endpoint does
not return a `status` field: per GitHub's documented schema each analysis
carries required `error` and `warning` strings plus identity fields (`id`,
`ref`, `commit_sha`, `category`, `tool.name`), and is listed newest-first.
`GithubClient#code_scanning_analyses` therefore normalizes each documented
response into one of four evidence states — success is never inferred from
HTTP 200 or from `results_count`:

- **succeeded** — `error` is present as an empty string and the identity
  fields needed as evidence (`id`, `ref`, `commit_sha`) are complete.
- **failed** — `error` carries the analysis failure text (retained verbatim).
- **malformed** — the response omits documented required fields (e.g. no
  `error` key, missing branch/commit identity, or missing `tool.name` /
  `category`), so success cannot be affirmed and configuration matching
  cannot be trusted; the attempt stays blocked.
- **unavailable** — no analyses exist for the repository at all.

`VerifyMergedRemediationAttempts` selects evidence from analyses that match
the finding's tool/category *and* live on the target branch, iterating
newest-first over matching successful entries until one is found whose commit
contains the merge — so a newer PR-branch, unrelated-configuration, or stale
rerun analysis can never hide valid evidence, and an error-bearing newer
analysis falls through to older successful evidence when it exists. Iterating
matters specifically because a newer entry can be a rerun of an older main
SHA after a valid post-merge analysis has already been uploaded: taking the
newest entry alone would yield `behind` on the compare, blocking the attempt
on `verification_blocked` while `awaiting_attempts` skips that status, so the
legitimate later analysis would never be reconsidered. When no matching
successful analysis contains the merge, the closest related analysis is
retained as blocked-attempt evidence (relevant analysis first, then any
configuration match, then the newest analysis). Blocked evidence records the
analysis `error`/`warning` text alongside branch/commit/configuration
identity. Resolution (`verified_fixed`) is only ever derived from that
structural evidence plus the alert no longer being reported open — never from
the merge itself or from aggregate result counts.

## Idempotent PR/issue link repair (#4052)

`Issues::ReconcilePullRequestSource.candidate_source_issues` exposes the same
run-first evidence ranking `#call` uses, without writing, so the
`issues:repair_pull_request_source_links` rake task can report and backfill
missing `parent_issue_id` links for PRs that synced before their originating
run's evidence was reconciled (e.g. a PR that stayed open past
`PR_SYNC_GRACE_PERIOD` before its local row existed). The task is safe to
re-run: it only ever links a PR with exactly one candidate source issue,
logs (and skips) any PR with conflicting candidates rather than guessing,
and — because a repaired link can retroactively prove a queued run is a
duplicate — routes any such run through the normal
`AgentRuns::RecheckIssueEligibility` cancellation path instead of leaving it
runnable.

## Fair-stride impact

None. `QUEUE_ORDER` already sorts by project and user in-flight counts ahead
of queue priority, so eager seeding adds queued rows per project without
changing which runs the scheduler starts. A project with many queued issues
still only gets its fair share of concurrent slots; the dashboard preview
simply shows the full backlog.

## What this is not

- **Not a capacity control.** Eager seeding creates runs; it does not start
  them. `max_concurrent_runs` + `Capacity::RunAdmission` decide what runs.
- **Not strict-priority ordering.** See `queue-priority-tiers` and
  `account-queue-fairness` for how queued runs are ordered and whether an
  account opts out of fair-share.
- **Not focus scoping.** See `focused-agent-runs`; eager seeding is
  orthogonal to what problem a run targets.
