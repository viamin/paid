---
parent: PAID
prefix: AUTO-MERGE
---

# Low-Level Design: Auto-Merge Strategy

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment records the shipped auto-merge policy after RDR-022 closed the large
> umbrella branch in favor of incremental delivery.

## Purpose

Paid lets project owners delegate the final merge decision under a narrow,
revocable policy instead of requiring a manual click for every pull request.
The current implementation splits that policy into:

- strategy evaluation for human-authored and bot-authored PRs
- a Dependabot-specific execution path for dependency updates
- project configuration that keeps auto-merge owner-controlled

An agent applies `paid-hold-review` only when a pull request it creates or
materially changes has a concrete human-only decision that ordinary delegated
checks cannot settle. Examples include an explicit design or intent approval
gate, a material scope or authority change, or another decision the project's
automation is not authorized to make. A user-facing change, a request for a
screenshot or review, normal CI or bot review, missing verification evidence,
or general caution is not such a decision; those follow their ordinary
verification or blocker path. An agent does not hold an existing pull request
merely because it encounters it while completing dependency or bookkeeping
work, unless its assigned task explicitly requires that review or hold.

This is a structured, per-PR hold — never an interpretation of prose — and it
blocks both scan-time eligibility and the last-mile merge activity. When it is
used, the agent records the unresolved decision, why delegated checks cannot
settle it, and the pull-request, run, and issue evidence in a durable
operator-visible update; the label remains the merge blocker. Held PRs appear
in the Inbox's merge-approval lane with a human-review summary, even if
ordinary approval/check signals have not yet been evaluated. A human releases
the hold by removing the label. A terminal execution stop on a draft PR remains
technical-recovery work and does not itself create a merge decision, but it
does not absorb or suppress an explicit `paid-hold-review`: the recovery action
and the concrete human-only decision remain independently visible.

Technical merge blockers are Paid state on the pull request, independent of
GitHub labels and label integration mode. Each bounded entry identifies a stable
key, the observed PR head, reason, responsible project issue and release
condition. Confirmed writes require project issue-management authorization.
Resolution records evidence and matches the exact entry version, preventing a
stale request from erasing a newer stop. Both actions are audited; semantic
judgment belongs to the authorized operator or delegated agent. Neither action
grants merge approval or bypasses the normal checks.

Unresolved technical blockers prevent scan-time auto-merge and every final
merge execution, including dependency-update and credential-fallback paths.
Final executors reload the internal state before merge I/O. A push, clean
review, policy change or green CI does not implicitly resolve a separate stop.
PR diagnostics expose technical work with its owner and release condition;
that state does not create a human-approval Inbox item. Agents use this path for
technical acceptance/integration stops instead of `paid-hold-review`. Existing
labels are never automatically reclassified from prose. Converting a verified
technical hold requires enforcing its internal replacement before label removal.

### Follow-up admission accounting

Ready-phase follow-up accounting requires an admitted coding run or an activity
retry that can identify its own prior admission, including a run that already
finished. An admission refusal or cross-goal collision preserves the
follow-up allowance and actionable labels. Recording an admitted run remains
idempotent across workflow replay.

### Technical acceptance follow-up

An otherwise idle ready PR with valid explicit technical blockers is eligible for
an ordinary PR follow-up. A `tdd_review_capability` blocker is the exception:
it remains a technical wait, with only the bounded `test_contract` review
recovery described in [TDD-PR-010](../tdd-test-review-prs/tdd-test-review-prs-specs.md#tdd-pr-010).
The run targets that PR; its responsible same-project issue is a reference, not
authorization to activate another work item. Derived main-CI diagnostics are not
work requests. Missing or paused owners, malformed state, unavailable checks,
and pending checks remain technical waits.

The scanner passes the current head, exact blocker entries and stable check
identities/status/conclusions through the existing focus-evidence payload. Queue
admission stores that snapshot on the normal run. A started attempt with the
same snapshot suppresses repeated polling. A changed head, blocker version, or
check observation permits reconsideration under the existing follow-up limits.
Unstarted cancellations do not permanently consume the work.

Queue and dequeue revalidate the task before execution. Changed head or entries
invalidate unstarted work; unavailable provider data defers it. Running work is
not cancelled. The prompt asks the delegated agent to verify release conditions,
record attributable evidence, and resolve only the matching version through the
public tool. Evidence-only work does not require a fabricated source edit.
Neither a queued task nor green CI resolves a blocker or grants merge approval.
Provider-read failures defer only that follow-up, allowing the remaining poll
decisions to proceed. Handled provider outages log at warn severity;
authentication failures retain error severity so credential repair is visible.
Existing scan trust, pauses, phase policy, pending-review gates, deduplication,
budgets, capacity, human holds and final merge gates remain authoritative.

| Decision | Alternative | Rationale |
| --- | --- | --- |
| Reuse PR follow-ups | Activate the responsible issue | Keeps same-work authority and avoids duplicate implementation PRs. |
| Snapshot existing internal entries | Interpret diagnostic prose | Bounds work and preserves separate main-repair controls. |
| Reuse run history and follow-up limits | Add a recovery ledger or scheduler | Existing retry and admission boundaries already own this work. |
| Agent verifies release conditions | Clear on green CI | Semantic acceptance requires evidence beyond check status. |

This segment captures the shipped behavior rather than the abandoned umbrella
PR strategy discussed in RDR-022.

## Shipped behavior

The core strategy is policy-only. Upstream scan layers gather signals about
approvals, CI, mergeability, stale reviews, review feedback, and dependency
resolution, then `Automation::Strategies::AutoMerge` converts those signals
into either a merge decision or a blocker snapshot that records exactly which
signals failed and which later checks were not evaluated because an earlier
gate already failed.

Auto-merge diagnostics read from that persisted snapshot instead of
re-evaluating eligibility a second time. The PR scan writes the snapshot onto
the synced issue row alongside `last_pr_scan_at`, so UI and chat surfaces can
report the same blockers the merge path used without making fresh GitHub API
calls or re-implementing the policy.

GitHub's Checks API and its Actions workflow-runs API are independent CI
inventories. A green check-run list is not complete evidence that an Actions
workflow ran: an Actions run can be waiting for approval, unavailable to the
token, or absent for the observed head while the check list remains green.
Before Paid reports CI as green for an Actions-backed automatic merge path, it
therefore reads the current-head workflow-run inventory as well as check runs.
An `action_required` workflow conclusion is an approval wait, not a test
failure or a rerunnable transient failure. Unavailable workflow inventory
fails closed, preserving the exact observed head as the boundary for a later
operator reconciliation. An available empty Actions inventory preserves
successful third-party-only check runs; it is not evidence that an Actions
workflow was expected.
Paid does not infer why GitHub requires approval or alter repository Actions
policy, contributor trust, secrets, permissions, or required checks. The
provider's supported approval operation remains an authorized operator action,
and must be revalidated against the current PR head, source repository, and
changed-file trust boundary before it is invoked.

Projects that opt into [staged CI](../staged-ci/staged-ci-design.md) distinguish
core draft checks from ready-stage merge evidence. A draft-skipped check is not
ready coverage. Non-draft scans and final merge requests require the configured
aggregate gates to succeed for the current head under the GitHub Actions app.
Missing or unavailable evidence remains pending technical work; it does not
request human-only approval or weaken existing review gates.

Human-authored PRs take the stricter path. They require owner approval,
successful checks, mergeability, fresh reviews for the current head, no
outstanding blocking review feedback, and resolved dependencies before a merge
decision is emitted. A blocking approval is treated as fresh when every commit
on the first-parent path from HEAD back to the approved commit is a clean
merge of the PR's base branch into the feature branch — i.e. a merge commit
whose second-parent side is reachable from the base branch tip and whose tree
is identical to its first-parent tree. This prevents `chore: merge origin/main`
refreshes (including those produced by Paid's own `auto_fix_merge_conflicts`
path) from dropping a PR out of auto-merge eligibility when they introduce
no author-side content. The first-parent path (rather than the full compare
response) is used because GitHub's compare endpoint is equivalent to
`git log BASE..HEAD` and also returns the base-branch commits that arrived
only through the merge's second parent; those single-parent commits are
content-free by transitivity once the merge's second parent is reachable
from the base branch tip, so the walk ignores them. Any commit that cannot
be positively classified as content-free continues to invalidate the
approval (fail closed), as does a post-approval range the first-parent walk
cannot fully return (the walk is bounded at the same 250-commit cap GitHub
imposes on its compare response; an over-cap walk is unclassifiable), and
the classification decision is logged so a stall is diagnosable.

The dependency gate evaluates qualified cross-project declarations through an
exact case-normalized project tracked in the same account and that project's
configured provider identity. A closed issue or merged pull request satisfies
the declaration only after that current provider read. An untracked,
inaccessible, open, closed-unmerged, or transiently unverifiable source remains
blocked; Paid-local completion state, sibling relationships, and agent
inference do not create dependency evidence. The existing unresolved-dependency
blocker directs operators to the declared dependency source without introducing
a separate dependency UI.

When an automatic rebase finds conflicts, the resulting existing-PR run is a
repair, not a continuation of general implementation work. Its trusted prompt
limits it to integrating the base branch and resolving the necessary conflicts
within the PR's existing task and approved intent; a needed change outside that
scope is reported for human direction. Before accepting the repair, Paid uses
the agent harness to assess the bounded diff evidence and fails closed when the
assessment is unavailable, malformed, or identifies out-of-scope author work.
The push can reach GitHub before its PR metadata reflects the new head. When
the first uncached read reports a different head, completion makes up to two
more reads within the same deadline. Only the matching read supplies the base
for the comparison. The assessor shares the configured runner order with
review verification. If route configuration prevents assessment, the durable
unavailable explanation identifies the attempted runner when available and the
structural route outcome (unavailable credential, unsupported route, policy
exclusion, or invalid configuration), without retaining provider text,
credentials, or prompt content. If a fallback is eligible, it reserves half the remaining
request time for alternatives. A selected-only run keeps its single runner.
Only a valid scope decision ends verification. Invalid output can use an
eligible alternative, subject to the same deadline. Each activity invocation
owns its refs, deadline and phase diagnostics, even on a shared worker.
The stop is bound to the assessed integration base and HEAD: scan-time eligibility records it as an
auto-merge blocker and the merge activity rechecks it against a freshly fetched
HEAD before provider merge I/O. An assessment for another HEAD cannot block a
newer independent result, while a later complete approved assessment for the
same base and HEAD is the bounded recovery route. Reassessment reauthorizes its
requesting actor before each provider and semantic operation and after external
work before publication, then fences both provider revisions before persisting
its immutable result. Requester attribution is optional historical context:
deleting the requester nullifies that attribution without deleting the evidence
or preventing the requester's final account-membership revocation. Revocation
during a provider comparison or semantic assessment refuses further work and
publication. A timed-out producer remains eligible only when its latest coding
and push phases completed in order, its later failed completion retains matching
bound scope evidence, and the result SHA is unchanged. Reassessment preserves
the timeout and original attempts; it never resumes coding. A current-range
immutable reassessment rejection is reused without another semantic request.
Repeated unavailable
or stale observations are idempotently retained; a recovered provider may add a
later approved result without mutating that history. For a failed automatic
producer or a proven post-push timeout, ordinary PR scanning may admit one
artifact-only reassessment per producer with unavailable evidence. If the base
advanced while the pushed head stayed fixed, the original unavailable result
can justify a fresh assessment of the current range. If a failed ref read
left the base unknown, the recorded pre-run and pushed head must both match
the producer before a fresh base can be used. This cannot authorize a
merge. The job compares and rechecks the newly admitted base and head, and
retains the original failure. Admission requires
current automatic conflict repair and continuation authority, an authorized actor,
trusted unpaused work, and remaining cost, token and follow-up budgets. It reserves
one existing PR follow-up allowance and atomically records its job and exact range.
Repeated scans or failed jobs do not renew this allowance. A completed assessment
means only a valid approved or rejected decision; unavailable evidence does not
spend that decision allowance. Recovery instead reserves each external execution
attempt before work begins and may use at most three attempts within fifteen
minutes of admission. Transient harness, timeout, and transport failures consume
that finite attempt and cost budget, then schedule the next attempt with bounded
backoff and jitter. Provider failures carry a machine-readable category derived
from the error type, HTTP status or typed transport cause. Rate limits, HTTP
408/429 and 5xx failures are transient; missing resources, other rejected API
requests and unclassified provider failures are terminal. Generic explanation
text never establishes retry authority. The scope assessor carries its typed
failure category separately from its explanation through reassessment; its
existing four-key activity payload remains unchanged. Incomplete comparison evidence,
authentication or configuration failures, and valid decisions are terminal and
actionable rather than retryable.

When a scan detects a new conflict, the new repair takes priority over checking
the old artifact. If the base advances between admission and execution or during
assessment, the worker cannot use the stale comparison. A fresh provider read
that still identifies the same pushed head allows a successor for the new base
within the reserved budget. Each attempt records its base. A changed head or
substantive rejection stops automatic reassessment.

Queued deliveries admitted before the retry-budget upgrade retain their original
single execution allowance. Derive any missing deadline from the original
admission time; never restart the window or discard consumed attempt history.
Expanded retry admission requires compatible consumer advertisements proving
loaded bounded-attempt accounting and typed assessor failure propagation, in
addition to timeout and replacement support. The same heartbeat requires loaded
markers from the job, automatic reassessment, range handler and scope assessor.
Recheck that cohort immediately before persisting and enqueueing every successor.
If compatibility is lost during assessment, refuse further automatic delivery and
record the missing capability and restoration action without renewing the original
job identity, deadline, consumed attempts or follow-up allowance.
Execution rechecks
current authority before external work and immutable publication, and fences the
admitted provider range. Each execution retains its 90-second ceiling; retries
are separately reserved deliveries. A
delivery that ended with `ActiveJob::UnknownJobClassError` before the request
started may receive one replacement delivery through the existing transactional
enqueue path. Recovery retains the failed job record, charged allowance and
failed delivery range, rechecks current authority and budgets, and binds execution to the current base of the
unchanged producer head. The replacement job identity fences replay of the old
delivery. A started or terminal assessment cannot use this path. If GoodJob
finished the recorded delivery but its request still says running, the scan
records the matching durable outcome or a failed delivery when none exists.
This reconciliation consumes no further allowance and does not rerun the job.
Approved or substantive rejected evidence is never retried through this route. The producer
and its original assessment remain immutable; an exhausted or unavailable recovery
remains a technical stop with its recorded outcome. This is a separate authorized
follow-up, not an extension of the completion activity's deadline.
Before initial reservation or replacement delivery, scanners verify compatible
consumer support through GoodJob's existing process heartbeat. Each consumer
advertises loaded timeout-artifact and replacement-range protocol support only
for its own process identity. Admission requires fresh compatible advertisements
from the live cohort and an available scheduler for the recovery queue. Fresh
means within GoodJob's own process expiry interval: the heartbeat runs on a
30-second task that a busy worker can delay for minutes, and a one-minute bound
left recovery refusing on loaded hosts while the consumer was alive. Missing,
mixed, stale or partial evidence leaves both the request and allowance unchanged.
Rolling adoption therefore loads compatible consumers before producers can admit
new work; source presence on disk or a Temporal worker heartbeat is insufficient.
This gate does not change the
separate review-freshness classifier or its policy exceptions.
It persists separate base-import and repair-authored paths so the normal update
comment can make that distinction legible to reviewers. A repair does not carry
an approval across substantive conflict-resolution content and does not change the separate auto-merge policy:
the existing fail-closed first-parent freshness classifier remains the sole
authority for whether current-head review is required.

The completion envelope around that assessment is bounded (#5310): the
existing-PR completion activity derives one finite deadline from its Temporal
start-to-close budget, bounds the execute-entry PR metadata read and comparison
reads that gather assessment evidence by that same envelope, deducts their
elapsed time before admitting the harness assessment request, and gives that
request only what remains after a deliberate publication reserve. It reuses
the already-persisted assessment — bound to the exact pre-run, integration-base, and pushed head
SHAs — on any activity retry rather than spending another request. The
assessment plus its durable persistence always precede PR publication; a
malformed, unavailable, or rejected decision persists the exact pushed commit
and bound scope status and then raises the typed non-retryable
`ConflictRepairScopeRejected` review stop. Publication on that stop path runs
only inside the remaining reserve, deduplicates its comment per repair range,
and is abandoned with a sanitized warning when the reserve is exhausted, so a
slow or unavailable GitHub publication can neither consume the activity's
remaining attempts nor replace the actionable typed classification with a
generic timeout. The activity records sanitized per-component elapsed
diagnostics on its phase record (bound scope status, PR-metadata, assessment,
and publication timings, and whether rejection publication was abandoned)
without persisting prompts or raw provider output.

The assessment input itself is complete-or-explicit, never silently partial
(#5312). Complete Git trees for the pre-run, integration base, and result
identify every path changed by the repair run. A path present in the
integration-base tree whose result blob and Git mode equal that tree's entry is a
mechanically verified base import and needs neither prompt space nor model
classification. A path absent from both trees remains unverified because tree
data alone cannot distinguish a base-side deletion from a repair-side deletion;
the model classifies it using the base-import range. The remaining complete
classification inventory contains only
unverified paths, making ordinary large-base-import/small-repair cases
independent of main-churn volume. Each unverified path is marked as inside or
outside the base-import range (the pre-run-to-integration-base tree diff), and
receives bounded repair-side evidence from the integration-base-to-result
comparison: a complete or truthfully excerpt-marked textual patch, or an
explicit no-patch note for binary and API-omitted diffs. When that complete
classification inventory or its per-path evidence cannot fit the established
bounds, or prompt-visible path metadata contains control characters, the
assessment fails closed before the harness call. Paid assembles mechanically
verified imports into the final result; the model must return approval or
rejection and classify every unverified path. Output validation remains strict:
every changed result path must be accounted for, a model base-import claim must
be inside the tree-derived base-import range, verified imports cannot be
repair-authored, and malformed or path-incomplete results are unavailable.
Semantic scope judgments remain with `agent_harness`; Ruby verifies only
structure and tree identity. The repair-side comparison retains its >=300-file
truncation guard; incomplete trees and oversized repair-side comparisons fail
closed.

Bot-authored dependency PRs take the narrower trusted path. Dependabot-like PRs
may skip owner-approval and review-feedback gates, but they still require the
project to permit dependency auto-merge, a supported executor author, green
checks, mergeability, and resolved dependencies. Today the merge executor is
Dependabot-specific, so other trusted dependency-update bots may be scanned and
diagnosed but are not reported as auto-merge-ready.

Execution is incremental rather than umbrella-driven. The dedicated
`DependabotAutoMergeJob` evaluates candidate PRs, merges at most one green PR
per pass, labels/comment-tags successful merges, and treats expected merge
rejections as logged no-ops rather than crashes. App-backed projects that have
a PAT push fallback configured reuse that fallback when a Dependabot merge is
rejected for a missing workflow permission. Terminal workflow-permission
failures reuse the PR row's merge-permission cooldown so Paid does not retry
the same permanent failure every poll cycle.

Auto-merge diagnostics are persisted as sanitized product data. Each merge
path appends an `AutoMergeAttempt` row for meaningful outcomes (merge, skip,
blocker, failure) so the UI, support workflows, and chat agents can explain
what happened without raw logs, tokens, webhook secrets, or stack traces.
Attempt rows are tenant-scoped through PostgreSQL row-level security keyed on
`projects.account_id`, so access follows project visibility.

GitHub's own mergeable/review state does not reflect Paid's stricter
freshness gate: an approval GitHub still counts as valid can be stale by
Paid's first-parent-walk policy above, so a PR the owner would consider done
sits green in Paid's dashboard while GitHub shows nothing for the owner to
do — the approving review is still on record there. When the persisted
auto-merge blocker snapshot reduces to exactly that stale-approval signal
(every other precondition green), the scan re-requests GitHub review from
the project's `owner_reviewer_login`, which puts the PR back in the owner's
native "Awaiting your review" queue. The request is guarded to at most one
per PR HEAD commit SHA: the workflow stamps `issues.owner_review_requested_sha`
only after GitHub accepted the request or confirmed it was already pending,
and the scan skips re-requesting until a new commit changes that sha.
A handled no-op or transient GitHub failure does not stamp the guard, so the
next poll can retry. A PR blocked by anything else (red CI, unresolved
threads, incomplete blocking reviews) is waiting on the agent, not the owner,
and never generates a request.

## Explicitly disabled optional screenshot workflows

The repository administrator may temporarily disable the known screenshot capture
and publisher workflows in `viamin/paid`; this exception does not apply to other
repositories. After a fresh provider read proves the exact workflow
ID, canonical path and `disabled_manually` state, their historical pre-execution
`startup_failure` is not an applicable CI requirement. The existing provider
record remains intact; no success or skipped result is fabricated. The exception
is limited to `.github/workflows/pr-screenshots.yml` and
`.github/workflows/pr-screenshots-publish.yml`, which are optional screenshot
infrastructure, not CI/system/security verification. Other conclusions, actual
failed checks, active workflows and unknown identities remain blocking. An
incomplete or malformed workflow inventory cannot authorize an exclusion. Run
paths may carry a GitHub `@ref` suffix; only the canonical path is compared with
the provider metadata. Unavailable optional metadata retains the blocking run
and the rest of the inventory without contributing a shared-health failure.
Global credential refresh and rate-limit handling remain unchanged. Re-enabling a workflow restores ordinary failure handling on the next
fresh read. This does not change GitHub event permissions or screenshot review
obligations and does not restore screenshot automation.

## What this is not

- **Not a blanket bypass of human control.** Projects must opt in through
  `auto_merge_mode`; `off` remains the default.
- **Not a rebase of PR #950.** RDR-022's decision was to preserve the shipped
  behavior via focused incremental changes, not to revive the stale umbrella
  branch.
- **Not a trust grant for arbitrary bots.** The simplified path is limited to
  dependency-update bots the project explicitly supports.
- **Not PR-body parsing.** A request for review in prose does not change merge
  authority; the explicit hold label is the only agent-controlled review gate.
  Nor is prose a substitute for the required structured label when an explicit
  human-only decision remains unresolved.

## Conflict completion ref freshness

Conflict completion reads current base and head OIDs through the uncached GitHub
ref interface within its metadata budget. Cached PR metadata supplies publication
fields only. Scope evidence uses the current base and requires the current head
to match the producer artifact. Missing refs, a moved head or failed ref reads
produce an unavailable assessment without an LLM request or additional budget.
Exact-range assessment reuse requires a fresh match of those identities.

## Standalone reassessment deadline

Standalone reassessment binds comparisons and evidence reuse to uncached base
and head refs, then rechecks both before publication. Normalized PR metadata
cannot establish those identities. Missing refs or a moved range retain the
scope stop within the existing deadline.

Artifact-only scope recovery shares its 90-second perform ceiling across
provider reads, comparisons, isolated semantic work and immutable publication.
Comparison and setup time cannot grant a fresh inference budget. The assessor
gives container teardown its own deadline before the publication reserve.
Automatic attempts use the time remaining in their execution window when it is
shorter than the job ceiling. The assessor uses a dedicated abort that
ordinary adapter error handlers cannot turn into a retry. Expiration yields
unavailable evidence only while bounded publication remains possible; otherwise
the existing finite job retry path retains the unresolved scope stop. Structured
phase timing names the boundary and elapsed budget without provider content.
Timeout evidence also retains the expired phase in its existing explanation.
If publication cannot finish, the terminal error retains that phase; historical
immutable evidence is not rewritten to add diagnostics.
This does not renew the producer, allow coding, or change retry allowances.

The standalone job's existing timeout wraps tenant/query-monitor setup as well
as its perform body. Its absolute deadline reaches the assessor and text route;
model resolution reduces the provider allocation, and late responses are not
accepted. Scope consumer protocol 4 requires the inherited job wrapper, all
assessor components, and text deadline protocol 1. It distinguishes workers
that can reassess an unchanged repair on a newer base from older workers that
would refuse the job after admission. Missing or mixed loaded
capabilities prevent new automatic admission without charging an allowance.

## Transient CI retry attempts

An authorized transient GitHub Actions retry reruns the complete workflow through
GitHub's existing rerun endpoint. Passing sibling jobs can produce plans and
reports bound to their workflow attempt; retrying only failed jobs leaves those
receipts stale when the final aggregator verifies the new attempt. Regenerating
the workflow keeps that provenance consistent without weakening validation.

Run-ID deduplication, transient classification, cooldowns, authorization and
existing budgets remain in force. A retry does not grant approval or make checks
green. The evidence verifier continues to require matching run, head, base,
candidate, plan and attempt identities.

## Rerun observation and repeated repair

Paid requests a rerun only for a GitHub Actions check whose failed workflow
and attempt are in provider inventory for the current head. It records each
requested attempt and its own observation deadline. Prior red jobs from those runs are suppressed while the
attempt is unconfirmed within the observation window or explicitly pending.
A new red attempt can trigger repair. A successful attempt supersedes red jobs
for repair routing. Other failures and new heads remain independent.

Automatic coding follow-up pauses after two consecutive matching validation
or infrastructure failures for the same PR head and focus. The park names the
failure and release condition. A new revision, a successful manual attempt,
or an explicit operational reset reopens the work. The scanner still evaluates
merge, review and independently focused work. The park does not reset or
invalidate existing artifact-only recovery.

## One-time design delivery authorization

An authenticated project owner can approve one design revision and explicitly
select follow-through in one operation. The authorization binds the repository,
tracked pull request, exact head, target design issue, current issue-intent digest
and reviewed criterion inventory. The owner explicitly identifies the target as
design delivery; links and titles do not establish that relationship. This
operation grants merge and evidence-gated closure for that revision only, even
when project auto-merge is off. It grants neither implementation nor deployment.
A normal approval without this selection leaves existing project policy intact.

A durable authorization records its actor, immutable scope, revocation and
observed merge revision. Before acting, Paid checks current actor permission,
issue intent, repository identity, explicit holds, phase policy and fresh merge
signals. GitHub receives the approved expected head. Changed heads require a
new decision; Paid approval does not impersonate a GitHub review or waive a
repository-required review. Revocation prevents further mutations, including
closure after merge. Polling resumes authorized work after lost deliveries.

The partial-closeout segment owns post-merge verification. The authorization's
explicit target receives revision-pinned delivery evidence, independently of
closing keywords. A report-only audit must account for every reviewed criterion
and the full issue scope before the existing guarded closeout service can close
it. Ordinary issue closure callbacks and admission control release dependents.

| Decision | Alternative | Rationale |
| --- | --- | --- |
| One-time owner authorization | Project-wide auto-merge change | The approved design can finish without broadening unrelated work. |
| Reuse guarded acceptance closeout | Close immediately on merge | Approval and merge do not establish complete delivered criteria. |

The owner boundary is ProjectPolicy#delegate_merge? (account owner/admin or
project admin in the same account). Deleted or deauthorized actors retain
historical attribution without retaining execution authority. Any currently
authorized project automation owner may revoke. Identity includes GitHub's
repository ID and local tenant/project/issue/PR IDs. Before external mutation,
remote issue title/body must still match the reviewed intent digest.

The operation persists before scheduling. A unique active authorization per PR
and per target prevents competing grants; duplicate identical submissions reuse
the existing record. Job concurrency and the existing closeout lease serialize
execution. Recovery includes merged PRs until closeout finishes. Revocation
cannot undo completed provider writes, but prevents subsequent writes after its
boundary recheck. Project/issue pause, upstream mode, phase stops and technical
blockers remain effective. Only auto-merge off receives a bounded exception.
Dependent jobs may be delivered repeatedly; existing admission idempotency,
including the periodic eligibility sweep, admits the eligible work only once.

CI repair also pauses after two consecutive automatic `ci_fix` runs with
`no_output/no_changes` on the same head and equivalent failed-check evidence.
The PR progress history counts only CI repairs; reviews neither consume nor
renew this allowance. Admission snapshots check names, provider identities,
conclusions and output digests. Original check/run IDs and attempt numbers
remain in the admission snapshot as provenance, not renewal authority. A new
head, changed failure content, successful manual repair or explicit operational
reset permits new
work. Missing evidence cannot establish renewal. Returning to previously
exhausted evidence on the same head does not replenish its allowance.

The scanner and locked queue admission enforce the same bound. The existing
technical blocker records the head, checks, run IDs and recovery action against
the source issue. An unlinked PR stays parked with a diagnostic to link its
source issue; Paid does not invent an owner issue. A renewed repair resolves
only this technical stop; CI and all other merge gates remain independent. This does not reinterpret run outcome
presentation (#6344), diagnose logs (#6342), or change issue-only no-output
continuations (#5317).
