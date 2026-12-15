---
parent: PAID
prefix: PR-ESCALATION
---

# Low-Level Design: PR Escalation Recovery

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment covers what happens after Paid stops working a pull request: what
> holds it stopped, how the owner sees it, and how it is cleared.
> `focused-agent-runs` owns the token fuse and the failure detection that
> *trigger* escalation; this segment owns everything downstream of the stop.

## Purpose

Paid escalates a PR when it can no longer make progress on its own — a failure
streak, a retry limit, a token cap, an infrastructure breaker. Escalation is a
handoff: the PR is now the owner's problem, and it stays stopped until the owner
acts.

A handoff nobody sees is a stall. The counters that stop a PR
(`draft_review_count`, `pr_followup_count`, `review_goal_retry_count`, tokens
spent against the project cap) live only in the database, so a stopped PR looks
identical to a PR that simply has nothing to do. This segment makes the stop
visible, gives it one deliberate clearing action, and keeps the paths that clear
it from drifting apart.

## What stops a PR

| Reason key | What trips it | Counter vs. limit |
|---|---|---|
| `failure_streak` | Draft review rounds or follow-up runs exhausted with the triggering condition unresolved | `draft_review_count` vs `max_draft_review_rounds`; `pr_followup_count` vs `max_pr_followup_runs` |
| `review_goal_retry_limit` | Review-goal runs keep failing | `review_goal_retry_count` vs the project's review-goal retry limit |
| `pr_auto_continue_token_limit` | Automatic runs on the PR have spent the project's token budget | tokens used vs `max_pr_auto_continue_tokens` |
| `operational_failures` | Provider/infrastructure failures burst *and* the PR went stale without meaningful progress | `consecutive_operational_failures`, `last_meaningful_progress_at` |
| `awaiting_approval` | A green PR, blocked only on owner approval, has waited past the project ceiling | `awaiting_approval_since` vs `pr_approval_escalation_hours` |

The first four reasons denote agent failure — Paid could not make progress.
`awaiting_approval` denotes an unanswered human gate: every
automatic-merge precondition except owner approval is satisfied and nobody
has answered it. It is the backstop, not the first response: the inbox entry
and the review re-request get a fair chance to work first, and past the
ceiling "nobody is coming" is itself the failure.

Escalation requires confirmation across `REQUIRED_STUCK_CONFIRMATIONS` scan
cycles (`stuck_confirmation_count`), so a single bad scan cannot stop a PR.
That confirmation gate applies to the failure detectors; the approval wait
carries its own time-based ceiling (`pr_approval_escalation_hours`, default
24 hours) because the stuck state it measures — an unanswered approval —
cannot be a scan artifact.

## The escalated phase is the hold

`pr_review_phase == "escalated"` is the whole of the hold. There is no
accompanying pause flag, because two fields encoding one state drift apart —
and a drifted hold is how a stopped PR becomes an invisible one.

Holding is enforced where the work is decided: while a PR is escalated, the scan
performs **recovery detection only**. It looks for the owner clearing the
escalation and for owner approval that unblocks auto-merge. It does not collect
CI, review-thread, merge-conflict, or conversation triggers, and it queues no
follow-up runs — on any path, including the skip-unchanged merge-conflict
rescan, which bypasses the escalated-phase branch entirely and so is gated
separately. A PR whose owner has
been asked to intervene does not keep getting worked while they think about it.

The operator's own per-PR pause (`auto_continue_paused`) is a different state
with a different owner. It excludes the PR from the scan entirely at the source
(`Issue.auto_continue_active`) — the owner asked Paid to leave the PR alone, so
Paid does not look at it. The system never sets it.

That asymmetry is the load-bearing rule: **the flag that removes a PR from the
scan must never be set by the system.** Every automatic recovery path — the
owner removing `paid-escalated`, converting the PR to draft, an operational
escalation clearing itself once failures recover — is *detected inside the
scan*. A system-set scan-exclusion flag deadlocks: the state that needs clearing
hides the code that would clear it, and the escalation comment's instructions
("remove the label", "convert to draft") silently become no-ops.

Escalation does not cancel automatic runs already queued for the PR. The hold
governs what work is *decided*, not what is already in flight; an in-flight run
finishes and reports, which is information the owner wants.

## Recovery paths

Three owner-initiated ways in, one outcome:

1. **Remove `paid-escalated` on GitHub.** The scan's escalated branch detects
   the missing label and clears the escalation.
2. **Convert the PR to draft on GitHub.** The scan restarts the PR into the
   `restarted` phase only after provider timeline evidence shows that a trusted
   owner converted it to draft after the current scan cycle began and while the
   cycle's recorded HEAD remains current. An escalated PR uses its escalation
   start as that cycle boundary. A ready cycle records its first observed ready
   timestamp and HEAD in `pr_ready_cycle_started_at` and
   `pr_ready_cycle_head_sha`; unrelated scans do not move that boundary. A new HEAD
   can begin a new ready cycle only while the provider still reports ready.
   Existing ready rows without that observation fail closed when already draft.
   Ready-phase conversions work in every label integration mode. Ignored-mode
   escalations retain the local `PullRequests::Unblock` dismissal contract from
   the label-integration-mode design. Fetch
   provider evidence before the row lock, compare the captured cycle under the
   lock, then remove any obsolete provider label after committing.
   A pre-existing draft state,
   label churn, an unavailable history, an untrusted conversion, or an event
   from a prior cycle is not an authorization.
3. **Unblock from the dashboard.** Applies the same clearing immediately,
   without waiting for a scan cycle, and removes `paid-escalated` on GitHub so
   the PR does not re-sync as escalated. The scan paths learn the PR's draft
   state from the live record they already fetched; Unblock has no such
   record, so it fetches the live pull request before clearing and clears
   into the phase that record shows — `restarted` for a draft, `ready`
   otherwise. A PR that was already draft when its escalation was dismissed
   has no draft-conversion event for the scan's ready-phase restart to
   consume, so a ready phase written for a live draft parks the PR outside
   every recovery path: the scan rescans it forever and dispatches nothing.
   When the live record cannot be fetched, the unblock is refused and the
   escalation preserved — an invented phase costs a silent stall, a refused
   unblock costs one retry.

All three converge on one clearing operation so they cannot drift apart.

Unblock does not enqueue a run. Deciding what a stopped PR needs next — a CI
fix, a review-thread pass, a rebase — is the scan's judgment, and guessing at it
from a button press produces the wrong run as often as the right one (a PR
stopped by a review-goal retry limit does not need a `create_pr`). Clearing the
hold returns the PR to the scan, which picks the work on the next cycle.

A fourth path clears the hold without an owner: an `operational_failures`
escalation whose failure signals have recovered dismisses itself and resumes
the existing follow-up path.

A `failure_streak` escalation also clears itself when a fresh scanner pass has
resolved the live pull-request head and exact-current-head review provenance
shows that the failure streak is no longer present. A completed `create_pr`, a
new head alone, review prose, cached checks, agent claims, or a failed GitHub
read cannot establish recovery. This path only removes the obsolete escalation
hold. It does not reset counters or reset
markers, grant a token allowance, queue replacement work, approve, or merge.
The dismissal decision durably records that it was system-initiated and binds
the recovery to the exact head SHA and the establishing review run's ID and
completion time. Optional evidence fields retain the existing progress-result
constructor contract. The scanner must successfully evaluate live feedback;
unresolved findings or unavailable reviews/threads retain the hold. Owner
dismissal retains its existing follow-up path.
The transition remains idempotent: a delayed escalation decision revalidates
the governing streak before applying, so a recovery observed after collection
cannot be overwritten by an in-flight stale decision.

For an `awaiting_approval` escalation the recovery path is the gate itself:
the owner approving the PR routes it to auto-merge on the next scan, which
merges it and clears the escalation — no label surgery. The escalation
comment therefore names re-approval as the remedy, not the agent-failure
steps ("remove the label", "convert to draft") that would be actively
misleading for a PR that already passed every other check.

## The approval-wait ceiling

The wait is measured from the scan's **first observation** that the PR is
blocked only on approval (`awaiting_approval_since`), not from PR creation —
a PR that was legitimately in review for a week has not been waiting on
approval for a week. Whenever any non-approval blocking signal appears (CI
failure, review feedback, a conflict, a stale approval, an unmerged
dependency), the stamp is cleared; if the PR later returns to
blocked-only-on-approval, the wait restarts from that observation.

The ceiling is per project (`pr_approval_escalation_hours`, default 24,
`0` disables). One day is long enough for the inbox entry and the review
re-request to work first. Because the escalated PR stays in the scan
(staleness ceiling applies to escalated PRs regardless of author), approval
is detected and the hold clears itself without manual intervention.

`awaiting_approval` deliberately inherits none of the behavior attached to
the agent-failure reasons: clearing it does not stamp the
`pr_auto_continue_token_limit` override, and its escalation carries no
failure-budget semantics — there were no failed attempts to reset.

## The clearing operation

Clearing an owner-initiated escalation clears everything the escalation counted:

- `pr_review_phase` → `restarted` when the PR is a draft, `ready` otherwise.
  The draft state is the live provider record at clearing time: the scan
  paths read it from the PR they already fetched, and Unblock fetches the PR
  before clearing (PR-ESCALATION-034)
- `pr_escalation_reason` → `nil`
- `paid-escalated` removed from the local labels array and from GitHub
- `draft_review_count`, `pr_followup_count`, `review_goal_retry_count`,
  `stuck_confirmation_count` → `0` — the confirmation count is what proved the
  PR stuck across scan cycles, so it cannot survive the owner's intervention
- `review_goal_retry_reset_at`, `operational_failure_reset_at` → now
- `ci_retry_requested_at` → `nil`
- for a `pr_auto_continue_token_limit` escalation, snapshot the current
  automatic-run usage and grant one additional allowance equal to the current
  project cap. The timestamp records the operator action; the baseline and
  allowance record its bounded authority.

The counters measure *attempts since the owner last looked*, not attempts for
all time. Escalation is the moment the owner looks, so clearing it restarts the
count. A clearing that resets the phase but leaves the counters at their limit
re-escalates on the next scan, which reads to the owner as the unblock button
not working.

The token-limit override is deliberately different: it is a bounded, one-time
additional allowance on that PR. At dismissal, Paid snapshots both the
recorded automatic-run usage and the project cap. Its effective limit is
`usage_at_dismissal + allowance_at_dismissal`; visible state reports total
usage, that effective limit, and remaining allowance. Later project-cap edits
do not rewrite an already approved allowance. Once the remaining allowance is
zero, Paid escalates again and blocks further automatic runs until another
explicit owner dismissal grants another bounded allowance.

Timestamp-only overrides created before this design are not approvals for a new
allowance. They have no baseline or allowance snapshot, so the scanner and
quality gate conservatively evaluate their already-recorded usage against the
current project cap. This neither resets spend nor silently authorizes more.

**System auto-dismissal releases the hold without zeroing the counters.** Its
justification — the owner has looked — is exactly what did not happen. An
infrastructure blip or recovered failure streak is not a reason to hand the PR
a fresh budget of draft rounds.

The clearing operation governs escalation only. Converting a `ready` PR to draft
is a restart, not a recovery, and keeps its own narrower reset. Escalated
restarts lock the issue while applying the proven transition, so concurrent
scans can grant that authority once only.

## Concurrency and boundaries

The clearing is applied under a row lock on the issue, so two owners clicking
Unblock at the same moment produce one clearing.

Unblock's live draft lookup runs before the row lock, like every provider
call; the open and still-escalated guards then apply the one clearing under
the lock with the fetched phase, so the owner counter reset and any
token-limit allowance are granted exactly once. A PR that becomes non-draft
in the window between fetch and lock is reconciled by the scan's ordinary
ready detection. A PR converted to draft inside that window, or between the
clearing and the first scan that stamps its ready cycle, joins the ready rows
without a cycle observation — the population PR-ESCALATION-033 already fails
closed on. That exposure is seconds wide and requires an owner converting
the PR while another owner unblocks it; it is distinct from the unblock
itself inventing a phase, which stalled every live draft.

An Unblock on a PR that closed or merged between page render and click is
refused and the row refreshed, rather than resetting counters on a PR nobody
will work again.

Recovery detection must keep running for as long as a pull request is
escalated: the scan staleness ceiling applies to every escalated pull request
regardless of author, so one whose GitHub `updated_at` has stopped advancing is
still rescanned rather than skipped forever.

Removing the label from GitHub is best-effort — a GitHub failure must not leave
the local clearing half-applied. The PR is cleared locally and the failure
logged; the next sync reconciles the label, and a stale `paid-escalated` on a
non-escalated PR does not re-escalate anything.

Clearing an escalation is authorized as running an agent on the project: an
owner who can start a run can clear a hold on one.

## Retiring the escalation-set pause

Escalations that predate this design set `auto_continue_paused`, which is
indistinguishable from an operator pause by the column alone. `pr_review_phase`
disambiguates: the operator toggle never writes the phase, so an open pull
request sitting at `escalated` was stopped by the system. A one-time migration
releases the pause on exactly those rows, returning them to the scan; every
other paused pull request keeps the operator's hold untouched.

The migration establishes system tenant access explicitly. `issues` carries
forced row-level security, so a migration that relies on an ambient tenant
context matches zero rows and silently succeeds having changed nothing.

## Blocked-work surface

Escalated pull requests surface only as `escalated_pr` entries in the operator
Inbox (`docs/intent/operator-inbox/`), which owns the behavior specification
(`OPERATOR-INBOX-002C`). `Inbox::EscalatedPullRequests` supplies the reason,
tripped counters, stopped age, and operator-paused indicator for that entry;
the Inbox scopes results to the operator's authorized projects.

## Decisions & Alternatives

| Decision | Chosen | Alternatives Considered | Rationale |
|---|---|---|---|
| Representing the hold | The `escalated` review phase, and nothing else | A dedicated `escalation_paused` column; reuse the operator's `auto_continue_paused` | Reusing the operator's flag deadlocked recovery, because the scan filters on it. A dedicated column would be a second field encoding one state, free to drift from the phase — the same failure one layer over. The phase already names the state; the fix is to make it actually hold. |
| Enforcing the hold | Recovery-only scanning while escalated | Keep collecting work triggers and gate them downstream; pause the PR out of the scan | Gating downstream is what failed: the escalated branch collected CI, review, and conflict triggers and queued follow-ups against them. Excluding from the scan hides the recovery paths. Deciding no work while escalated puts the hold where the work is decided. |
| Which flag excludes a PR from the scan | Only `auto_continue_paused`, only ever set by the operator | Exclude on escalation too | Recovery is detected inside the scan, so anything the system sets must not hide the PR from it. The operator's pause is safe to exclude on because the operator also clears it. |
| Clearing semantics | Full reset of every escalation counter | Reset only the counter named by `pr_escalation_reason`; clear the phase and leave counters intact | The counters mean "attempts since the owner last looked". A partial reset lets a second cap re-trip immediately, which is indistinguishable from a broken button. |
| Operational auto-dismissal | Releases the hold, leaves counters | Apply the full reset like the owner-initiated paths | The full reset is justified by owner attention, which auto-dismissal does not involve. Recovering infrastructure should return the PR to work, not grant it a fresh failure budget. |
| Token-cap override on clearing | Snapshot usage and grant one additional allowance equal to the then-current project cap | Zero the token usage; raise the project cap; standing waiver | Token spend is real and already incurred; it cannot be un-spent. A snapshot makes the owner's authority explicit, visible, PR-scoped, and bounded; a timestamp-only legacy record is not a new approval. |
| What Unblock enqueues | Nothing; the scan picks the work | Enqueue a `create_pr` follow-up immediately | What a stopped PR needs next is a semantic judgment the scan already makes from live PR state. A button that hardcodes `create_pr` queues the wrong run for a PR stopped on a review-goal retry limit. Costs one poll cycle. |
| Unblock draft resolution | Fetch the live provider PR before the single clearing; refuse the unblock when the fetch fails | Default the phase to ready; trust a locally cached draft flag; clear first and correct the phase afterwards | The phase decides which automation owns the PR next, so it must match the provider's draft state at clear time. A ready default stalls every live draft (no conversion event exists to restart it), a cached flag can be stale, and a later correction would re-run the clearing — resetting counters a second time and granting a second token allowance. A refused unblock is honest and retryable; label removal stays best-effort either way. |
| Approval-wait origin | First scan observation of blocked-only-on-approval (`awaiting_approval_since`) | PR creation time; the last green CI run | The wait is a property of the approval gate, not of the PR. Creation time counts review time the owner was never asked to answer for; the gate can also open and close as other blockers appear, so the stamp resets when they do. |
| Approval-wait ceiling | Per-project hours (`pr_approval_escalation_hours`, default 24, 0 disables) | A fixed constant; scan-confirmation counts | How long an owner should take is a team property. The failure detectors need scan confirmations because their signal can be a scan artifact; an unanswered approval cannot be. |
| Queued runs at escalation | Left alone | Cancel them, as the operator pause does | The hold governs what work is decided next, not what is already running. A run in flight finishes and reports, which is information the owner wants before deciding. |
| Where blocked PRs surface | Dashboard panel querying issue state | A `Notifications::Rule`; a per-project page only | Notifications are event-shaped and dismissible; a stopped PR is a standing condition that should be visible until it is cleared. The account dashboard is where cross-project standing conditions already live. |
| Unblock scope | Escalated PRs only | Also list and clear operator-paused PRs | An operator pause is a deliberate choice, not a fault. Listing it as blocked work would invite clearing a hold the owner meant to keep. |

## Open Questions & Future Decisions

### Deferred

1. Whether repeated unblocks on the same PR should be capped or surfaced — an
   owner can currently unblock the same PR indefinitely, which is churn rather
   than progress.
2. Whether the panel should extend beyond escalated PRs to other standing
   stops (quality-paused projects, dependency-blocked issues, runner-retry
   abandonment) under one "blocked work" heading.
3. Whether unblocking many PRs at once needs a throttle, given that PR-tier runs
   outrank queued issue work and `max_concurrent_runs` is small.

## References

- `docs/intent/focused-agent-runs/focused-agent-runs-design.md` — token fuse and
  the failure detection that trigger escalation
- `docs/intent/queue-priority-tiers/queue-priority-tiers-specs.md` —
  `QUEUE-TIER-006`, which relies on the scan source's exclusion rules
- `docs/rdrs/RDR-031-focused-agent-runs.md`

## Temporary suspension of PR limits

An authorized project editor may set `pr_escalation_limits_suspended_until`
to an explicit UTC instant or clear it to end the suspension. While current time
is strictly before that instant, the ready-phase total follow-up count and
failure-streak limit, and the automatic PR cumulative token cap, do not stop
PR work. Scanner admission and execution quality checks share the same policy.
Draft review rounds, review-goal retries, operational failure breakers, per-run
limits, approvals and technical merge blockers retain their normal behavior.

The original limits, counts, token history and individual PR allowances remain
unchanged. At the exact expiry instant the limits apply again to retained
history, without a restoration job. Expiry never cancels already running work.
Existing escalations require the normal explicit unblock action; setting a
suspension does not clear them or grant a token allowance. Project settings and
the authorized settings tool expose the deadline and audit the actor and
accepted UTC deadline, including an explicit null when cleared. Malformed
values, including non-timestamp JSON values and impossible calendar dates,
are rejected before persistence. The settings form preserves invalid input
when displaying validation errors so a correction cannot inadvertently clear
an existing suspension.

Local delivery and running-worker adoption are distinct. A deadline stored in
the database has no effect on workers that have not loaded this policy.
