---
parent: PAID
prefix: FOCUSED-RUN
---

# Low-Level Design: Focused Agent Runs

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment covers single-problem-per-run scoping for PR follow-up work
> (RDR-031). Focus is shipped as default behavior; the rollout feature flag
> described in the original RDR has been removed.

## Purpose

When a PR carries several unrelated problem classes at once (failing CI,
unresolved review threads, merge conflicts, conversation comments), an
all-in-one run spreads the agent's attention across them, produces shallower
fixes, and misattributes quality. Focused runs scope a single agent run to a
single problem class so the agent goes deep on one thing and the quality
score judges it against only that thing.

## The `focus` concept

`focus` is a field on `agent_runs`, **orthogonal** to `goal`. `goal` decides
*how* the agent executes (create code, review code, enhance an issue);
`focus` decides *what PR problem* the agent targets within a run.

Focus values (`AgentRun::FOCUSES`): `general`, `ci_fix`, `review_feedback`,
`merge_conflict`, `conversation`, `performance_regression`,
`issue_implementation`, `label_action`.
`general` is the unscoped default and reproduces the legacy all-in-one
behavior; manual/quick runs keep it. The column is non-null with a
`"general"` default, so every run — old or new — resolves to a focus.

### Reproducible CI setup repairs

When a current-head required check fails during setup, the normal scanner may
admit one existing-PR `ci_fix` run. The admission packet is immutable for that
attempt and carries the current head, the failing check's identity (check run
id, workflow run id, and the attempt the Actions run reports), bounded failure
evidence, and the exact verification command when the check provider supplied
one. The GitHub Checks API exposes no per-check command, so when the provider
records none the prompt derives the failing check's own workflow commands from
the repository's CI workflow file at that head — the trusted source for what the
check runs — and requires the agent to name the failing step's exact command.
The repository test command appears only as a labeled last-resort fallback for
the case where no workflow command is available.

The agent owns the semantic distinction between a repository defect and an
unavailable execution image. A missing or unreadable log is incomplete
evidence, never a repository defect. An environment diagnosis keeps any
technical blocker and names the environment owner plus the evidence needed to
resume; it does not remove required checks, weaken coverage, or authorize a
merge. A repository repair must rerun the intended command and the scanner and
merge gate must observe the actual required check green on the resulting head.
Existing repair ownership, active-run exclusion, stale-head checks and
`PullRequests::RepeatedRepairFailure` remain authoritative.

`Ci::FailureContext#setup_failure?` decides when the evidence cannot support a
repository-defect conclusion: a check that could not start, produced no log, or
failed on a missing dependency or unreachable service. Only then does the
repair prompt add a `Setup Failure: Repository Or Environment?` section with
the failing check's `check_run_id`, `workflow_run_id` and `run_attempt`. The
section names the `ci_environment_unavailable` technical merge blocker key, so
an environment diagnosis reaches the parking path in
`PullRequests::RepeatedRepairFailure` instead of ending as an unbounded repair
attempt.

## Focus resolution

The PR scanner resolves focus from the triggers it collected, not from a new
operator input. `ScanPaidPrsActivity::TRIGGER_TO_FOCUS` maps each trigger
type to a focus, and `FOCUS_PRIORITY` selects the single highest-priority
focus present:

```
merge_conflict > ci_fix > review_feedback > conversation > performance_regression > issue_implementation > label_action
```

Triggers that map to no focus (or none present) fall back to `general`. The
resolved focus flows through the workflow into the created agent run.

## Focused prompt scoping

`Prompts::BuildForPr` accepts the run's `focus` and:

- **Includes only the section for that focus** (`include_section?`,
  `scoped_section_for_focus`) — a `ci_fix` run gets the CI section, a
  `review_feedback` run gets the code-review section, etc. `general` and
  `label_action` keep all applicable sections (all-in-one behavior).
- **Collapses the priority list to a single item** (`focused_priority_list`)
  describing only the scoped task.
- **Appends an "Other Issues on This PR (Deferred)" section**
  (`other_issues_section`) listing the other present-but-deferred problem
  classes, with an explicit instruction to ignore the fix-forward directive
  for them so the agent neither regresses nor silently fixes them.

## Linked CI and review repairs

The project opt-in `paired_pr_repairs` allows one repair to address a
trusted inline finding and a failing CI diagnostic at the same file and
line. The scanner keeps the primary focus. Prompt preparation checks the
admitted head, the current PR head, the original review commit and the
completed check's head. One unambiguous match makes both inputs available
to the coding agent. It must verify the shared cause before editing and
report separate review and CI evidence. A location match alone proves
neither causation nor resolution.

The shared-cause rule applies even when a custom template omits priorities.
Technical acceptance follow-ups keep their own scope. When a pilot CI
repair excludes review feedback, the prompt hands no threads to assessment.
Deferred CI summaries use check status alone. Only a CI repair needs the
workflow configuration, and pairing uses the existing bounded log excerpt.
Only a complete, unambiguous diagnostic in the redacted check output can
qualify. Assessment must match the captured trusted thread version and the
run's resulting head, or the admitted head for a no-change run. Paired CI
repairs use the same bounded review recovery as review repairs.
GitHub can clear a comment's current line when a repair replaces that line.
For a paired assessment, the original line may restore the captured location
when it matches the recorded finding and the entire trusted version still
matches. Resolution continues to verify the current thread and head.

The pilot covers automatic CI and review repairs with one trusted thread
and one failing check. Conflicts, recovery runs, unrelated review findings,
missing evidence and stale revisions keep their usual scope. CI output
remains quarantined. The preparation phase records the paired inputs for
comparison with subsequent CI results and thread assessments. Each gate
retains its own evidence and remaining work is eligible for ordinary scans.

## Review-thread closure evidence

The review-feedback prompt captures trusted unresolved thread identities so a
follow-up can address the feedback, but capture, successful execution, a push,
or a rebase are not proof that any particular finding is repaired. Before the
public GitHub mutation, `AssessFollowupReviewThreadsActivity` obtains a fresh
agent-harness judgment over the captured threads at the current head. Its exact
structured response is mechanically checked for explicit authorization, captured trusted IDs, a
supported disposition, explicit rationale, the observed head SHA, and a digest
of the exact thread content assessed. Complete evidence is paginated only for
captured threads and is bounded by finite request, page, comment, and byte
budgets; missing or cyclic cursors and budget overflow fail closed rather than
authorizing a partial thread. `ResolveReviewThreadsActivity` reads the head and
threads again immediately before its mutation, and requires every authorized
thread digest to remain unchanged. The workflow leaves findings open when
either boundary is unavailable, invalid, stale, or inconclusive. The Temporal
patch guard retains old recorded resolution commands for replay until the
patch-guard sunset sweep authorizes their removal. This preserves valid no-code
dispositions (for example invalid, outdated, or already-fixed feedback) without
hiding feedback appended after assessment or equating unrelated changed lines
or generic agent success with repair evidence.

The PR scanner consumes that public thread state at the next admission
boundary. A body-only-capable reviewer is not assumed to have produced only a
top-level finding: when its latest review has inline comments and none of their
threads remains unresolved, the scanner treats that inline feedback as closed
and does not enqueue the same coding follow-up again. Associated-comment state
is checked before timestamp-based body-only follow-up decisions, including for
a fresh review. A genuine top-level-only
finding remains actionable, as does any review whose comment data cannot be
fetched. Changed files are not closure evidence; partial or unrelated changes
continue to require an open thread or a fresh reviewer disposition.

## Existing-PR no-change presentation

An existing-PR coding run can finish without a Git diff after producing an
agent answer, attempting an external follow-up, or reaching an unavailable or
inconclusive verification boundary. The persisted `no_output`/`no_changes`
lifecycle records Git change detection; it is not a claim that the agent had
no answer or that follow-up verification did not run.

Run detail, list, and authorized API projections derive a compact outcome only
for existing-PR `no_changes` runs. The projection reports no Git changes,
whether a main-agent attempt preserved output, and the existing
review-thread assessment/receipt state. Recorded output follows the run's
observable-work rule — successful and timed-out main runner commands preserve
their output in the attempt record — while `no_output` rows with no main-agent
attempt remain unknown. Absence of an assessment is displayed
as not run; unrecognized structured state remains unknown. The projection
never examines agent prose and does not persist a new disposition. The
recorded status label stays in the run-list badge; the no-change fact is
appended beside it rather than replacing it.

This is presentation evidence only. It does not alter run status, admission,
retry, holds, budgets, thread closure, review readiness, or source closure.

## Empty repair reconciliation

An existing implementation PR can become empty when a valid corrective
follow-up removes its remaining source change. Completion reads the current
named base and head before and after the immutable comparison. Missing,
truncated, or moved evidence is not an empty diff. When the range is empty and
there is no competing active PR owner, Paid records either `already_represented`
when the existing agent-harness source-closure assessment still authorizes the
source acceptance, or `withdrawn` when it does not. Neither outcome completes
the source issue or weakens review, CI, MainCI, intent, allowance, or technical
gates. The latter remains actionable on the existing PR; it is not a request to
create a replacement PR.

The completion boundary publishes this evidence through the existing PR body:
it replaces delivery and technical-outcome claims, normalizes the source
association to `Closes` only when source acceptance is already represented,
and gives the applicable next action. It re-checks ownership immediately before
recording that outcome. A withdrawn outcome records a head-bound technical
merge blocker owned by the source issue, with completion of the missing source
acceptance as its release condition. Labels retain their existing authoritative
lifecycle. When a later fresh named-base comparison is non-empty, the
completion boundary releases that withdrawn blocker through the observed-head
resolution path, so continued repair on the same PR can proceed.

## Focus-scoped quality scoring

Quality weights are selected per focus (`QualityMetric::FOCUS_WEIGHTS`,
`QualityMetric.weights_for(focus:)`) instead of the single composite
`SCORE_WEIGHTS` table. A `ci_fix` run is weighted mostly on `ci_passed`; a
`review_feedback` run is weighted mostly on `focus_resolved`. `general` runs
keep the composite weights, so their scores are unchanged.

## Conversation feedback consumption

The scanner's conversation-comment cutoff decides which trusted comments are
still "new" enough to admit a follow-up run. Only a `completed` `create_pr`
run whose focus includes the conversation section may contribute its
`completed_at`: a focused run that excluded conversation feedback cannot
acknowledge it. A terminal `no_output`/`no_changes` `create_pr` run is a
valid no-change outcome for the feedback it was shown, but its status hides
it from the completed-run lookup — so the same trusted comment kept
re-admitting follow-ups (#5180).

`check_conversation_comments` therefore considers completed `create_pr` runs
and `create_pr`/`no_output`/`no_changes` runs whose focus includes the
conversation section — `conversation` itself, plus unscoped `general` and
`label_action` (the same rule as `Prompts::BuildForPr#include_section?`).
For recorded prompt preparation, the cutoff is immediately before the start
second of the latest successful preparation, provided it finished before
terminal completion. Provider comments can have whole-second timestamps while
phase clocks retain fractions; same-second ordering is therefore ambiguous.
Retain those comments conservatively rather than claiming they were shown.
Completion time cannot acknowledge a comment that arrived after the prompt
was assembled. A failed or late preparation supplies no acknowledgment;
legacy runs with no preparation record retain a cutoff immediately before
their completion second. A subsequent preparation in a later second consumes
already-shown feedback normally; no run timestamp or allowance is changed.
Take the maximum context cutoff across all eligible run history, rather than
choosing by completion order, so a late-finishing older prompt does not hide
a newer context or cause duplicate follow-ups. This is a scalar indexed
phase lookup in the existing project/PR history query; it neither loads all
phases nor rewrites run timestamps. Other focuses consume nothing. All other cutoff
consumers (review threads, changes requested, review-bot status, CI, policy
and budget gates) keep using completed runs only.

### Explicit operator acceptance reports

An authorized project operator may use `record_operator_acceptance_report` to
record a trusted PR conversation comment as acceptance evidence rather than a
coding request. The recorder fetches the comment and current provider head,
then writes the existing account activity audit event with the project/PR,
authorized actor, comment identity and body digest, exact head revision,
environment, results, and unrun capabilities. It creates no `AgentRun`, does
not alter comment watermarks, counters, budgets, or active owners, and is
idempotent for the same comment body and revision. The fetched head scopes the
report-only purpose; recording does not certify which revision was tested or
satisfy separate CI, review or operating-acceptance requirements. An unavailable current head
defers recording before an audit receipt is created.

The scanner suppresses only an exact current receipt: same PR, comment ID and
body digest, and current head revision. A mismatched receipt, changed comment, stale head,
untrusted comment, Paid status comment, or later neighboring actionable comment
therefore remains distinct and follows ordinary trusted-comment admission.
Without verified revision data, recording and automatic conversation admission
defer without acknowledging the comments.
Purpose is selected by the explicit authorized operation, never inferred from
keywords or prose. Existing account activity UI/API/MCP audit readers expose
the receipt and its provenance. Prepared PR prompts carry matching reports as
quarantined acceptance evidence, separate from actionable conversation
instructions; a later genuine request still follows normal queue and prompt
preparation, with ordinary duplicate admission protection.

## Standalone review-feedback routing

Standalone GitHub review bodies use the same latest-review-per-author and
completed-run cutoff mechanics as `CHANGES_REQUESTED` reviews. A nonblank
trusted `COMMENTED` review body may therefore route one normal
`review_feedback` follow-up even when GitHub cannot create an inline thread.
A clean verdict produced by the configured Paid Agent reviewer carries its
review marker, and a configured review-bot summary matching the shared
clean-review classifier is excluded from standalone findings even though
GitHub represents either as a nonblank `COMMENTED` review. A later clean review supersedes
the earlier body, and reviews observed before the completed-run cutoff are not
requeued. This is prompt context only: it does not manufacture a review-thread
identifier, resolve review state, or renew retry and allowance budgets.

A configured bot's `COMMENTED` review that has associated inline comments is
not an independent standalone finding. It continues through the existing
thread lifecycle, including resolved-inline suppression. The standalone route
requires a known absence of associated inline comments for such bot reviews;
unavailable comment state remains an incomplete review gate, not coding work
or an all-clear result. Human standalone findings retain their existing trust
and cutoff rules.

## `focus_resolved` attribution

A new `focus_resolved` metric (0.0 / 1.0) measures whether the focused
problem was actually resolved. The scanner writes it back to the previous
run's automated `QualityMetric` on the *next* scan cycle by comparing PR
state (`record_focus_resolution` → `focus_resolution_scores`):

| Focus | Resolved (1.0) when |
|---|---|
| `ci_fix` | all CI checks green (deferred while checks still pending) |
| `review_feedback` | no unresolved review threads remain |
| `merge_conflict` | PR is mergeable |
| `conversation` | no actionable conversation trigger remains |
| `performance_regression` | the page load finding the run targeted is resolved |
| `issue_implementation` | linked-issue requirements met |
| `label_action` | actionable labels cleared |

The composite score is recomputed with the focus-specific weights once the
`focus_resolved` value lands. Attribution runs only for the focuses in
`FOCUS_RESOLUTION_ATTRIBUTION_FOCUSES` (i.e. not `general`).

## Verified follow-up thread resolution

Follow-up thread resolution binds its semantic assessment to a complete
immutable comparison file list within the request's file ceiling. The GitHub
client raises a typed unavailable error when the local ceiling or upstream
file-list cap prevents proving completeness, rather than silently dropping
paths. Required per-file path/status, blob identity, nonnegative change counts
and rename provenance are checked before returning evidence; status must match
the provider's [diff-entry schema](https://github.com/github/rest-api-description/blob/main/descriptions/api.github.com/api.github.com.json).
Absent binary patch text is permitted. The bounded diff keeps every file's
metadata and shares the patch budget among complete or explicitly marked
excerpts. If complete metadata and minimum per-file excerpts cannot fit, the
assessment remains unavailable before calling the model. File omission cannot
authorize resolution. Patch and thread excerpts retain explicit byte-budget markers. Only
thread IDs actually included in the bounded prompt receive content-version
bindings and may be authorized; omitted findings remain actionable.

## PR automation fuses

Focused runs still need a hard spend fuse because a repeated PR follow-up can
fail before resolving its focus. Each project has a
`max_pr_auto_continue_tokens` cap for automatic runs tied to a single pull
request. Before the poll workflow queues another automatic create-pr or review
run for a PR, `CheckQualityGateActivity` sums recorded tokens from prior
automatic runs on that PR. If usage has reached the cap, the workflow skips the
new run and escalates the PR instead.

Escalation hands the PR to the owner. What holds it there, how the owner sees
it, and how it is cleared belong to `pr-escalation-recovery`; this segment ends
at the decision to escalate.

## What this is not

- **Not parallel runs per PR.** Runs are sequential — one focused run per
  scan cycle; the next poll schedules the next focus. Parallel runs on the
  same branch would conflict.
- **Not a new `goal`.** Focus is orthogonal to execution mode; it does not
  change container/review/issue-creation flows.
- **Not per-project configurable weights.** Focus weight maps are
  hard-coded today; per-account tuning is deferred until validated.

## Temporary escalation limit suspension

The project deadline defined by `PR-ESCALATION-028` suspends ready-phase
follow-up count/failure-streak limits and the cumulative automatic PR token
cap. Both scanner and execution admission consult the same deadline.
Expiry restores enforcement against retained usage; per-run execution limits,
draft review limits, review retry limits and operational failure breakers
remain authoritative throughout.

## No-change review reconciliation

Comparison evidence first includes complete patches when they fit the existing
aggregate budget. Otherwise every file retains metadata and a marked minimum
excerpt; remaining bytes go first to files named by captured review findings.
Unused budget is available to the remaining files rather than imposing a fixed
4 KB prefix on every patch. Omitted code cannot authorize a resolution.

Prompt preparation records captured thread versions. No-change completion marks
that scope pending before publishing its terminal status. Assessment persists a
bounded outcome, reason, observed head and exact thread versions on the run;
provider messages and response bodies are excluded. Pending, inconclusive,
invalid and unavailable assessments leave review threads open.

A clean bot review with an open thread supplies only thread feedback.
The scanner checks the captured thread versions before escalating at a draft
or ready follow-up limit. A parked assessment consumes no additional round.
An independent finding or an eligible recovery still faces the configured limit.

The scanner offers one focused checkout-based recovery after an inconclusive
assessment with no supported resolution. Normal queue admission records the
recovery against the PR head and exact trusted thread versions. Prompt
preparation rechecks that scope before coding. Verification can supplement
the diff with a bounded source excerpt at the same commit. Further
thread-only work for that scope waits for an explicit retry or changed
feedback. A new head alone does not release an inconclusive scope (pending and
unavailable assessments stay head-scoped, so a push can retry them): the thread
versions include
each comment's current anchor, so a push that touches the commented code moves
or outdates the anchor and changes the scope, while a push elsewhere (a CI fix,
other feedback) leaves it identical. Re-admitting on every unrelated push
repeated the same inconclusive run once per head. Recovery stays bound to the
head it was assessed on. Pending and unavailable assessments retain their
existing stop. Recovery spends normal allowances and creates no merge authorization.
Independent CI, conflict, conversation and review-request work remains eligible.
Resolution still checks current head and thread versions before GitHub writes.
Activity and scanner behavior changes without changing workflow command order.

When unchanged feedback is parked on a ready PR, the scanner also checks
for an independent technical acceptance task using the current head, checks
and existing admission rules. The acceptance prompt excludes review work
and carries no thread IDs into resolution.
The coding agent tests the finding in its isolated checkout before editing.
The verifier can compare a bounded agent report with the captured thread and
current source. The report is untrusted and cannot authorize resolution alone.
If a focused recovery is still inconclusive, a different eligible verifier
can examine the evidence once within the same assessment deadline.

A marker-bearing clean `paid-code-reviewer` verdict on the current head
supersedes that reviewer’s older unresolved threads for scanner admission. This
is intentionally a scanner projection, not a GitHub thread mutation: the
threads remain visible until an explicitly authorized resolution flow closes
them. A stale verdict, unavailable head identity, or a thread authored by
another reviewer remains blocking.

### Retrying unavailable review verification

When a no-change follow-up is parked because GitHub evidence was unavailable
or verification timed out, the scanner schedules verification of the original run. The
background job rechecks the current PR, authorization, captured head and
trusted thread versions. Recovery shares the scanner's activation and author-trust
rules, including trusted feature labels and parent activation; it retains the
phase authorization check. It records the attempt under the run lock before
external reads. The scanner can request up to three attempts, due one, five
and fifteen minutes after the previous failure. A duplicate scan cannot spend
the same attempt twice. This path never starts coding or resets review rounds.
Only the existing evidence-backed resolution can close a thread. A completed
inconclusive assessment remains eligible for the ordinary focused recovery.

An earlier diff budget failure gets one reassessment with the compact
evidence format. If the evidence still does not fit, the scanner stops
retrying that run. All reasons share the same attempt counter.

For a provider failure, the selected attempt's OOM flag confirms a retryable
memory kill. The scanner can schedule each remaining retry, in the existing
one-, five- and fifteen-minute order, with the first currently eligible
fallback absent from the complete bounded history of attempted and claimed
runners. The claim preserves the original diagnostics and accumulates the
bounded request history. After collecting evidence, the job rechecks
authorization and runner eligibility before sending one request. The scanner
waits for the grace period before reporting a lost claim or pending request.
A failed or unavailable verifier triggers an Inbox alert; an ineligible
failure, exhausted allowance or exhausted candidates stops with an actionable
Inbox item. The [OOM model](../../../formal/review-verification/OOM.md)
checks progress across successive OOMs while an eligible alternative remains
available.

A pending review assessment can lose its worker between recording evidence
and completing verification. After a grace period longer than the assessment
timeout, the scanner may request the existing bounded verification job.
The job checks the original workflow before claiming a pending assessment.
A still-running workflow retains responsibility. Expiry never authorizes
coding or thread resolution. A blocked scope with no automatic retry left
requires an explicit recovery action in the Inbox.
An authorization is an intermediate result. A resolution receipt or
fresh evidence of the changed scope ends that wait. The scanner keeps
the feedback guard separate from the Inbox action so that retiring an
obsolete action cannot reopen automatic coding for the old feedback.

For large comparisons, Paid uses the complete file listing below GitHub's
300-file cutoff. If the standard excerpts do not fit, the prompt uses a
compact manifest with all file metadata and reserves patch space for the
reviewed paths. It marks omitted patches explicitly. Incomplete comparisons
and evidence that cannot fit remain unavailable with a specific reason.

### Bounded assessment recovery

When the primary runner cannot verify feedback, the assessment can use the
owner's fallback order only when at least one fallback is usable under the
request's availability, privacy-policy, and credential gates. With an eligible
alternative, each runner gets at most half the shared budget. Selected-only
runs and runs with no eligible fallback retain the full single-runner budget.

One assessment activity may make at most two text requests sharing the existing
120-second request budget including cleanup. Each request receives only the
remaining time; the first request retains its existing allowance.
Pass the precise remaining duration, including fractional seconds, so clock
sampling cannot truncate the first request or discard a final partial second.
Only unsuccessful responses without a permanent failure signal and transient
harness failures may retry. Typed authentication, configuration, rate-limit,
billing and quota signals do not retry; unknown unsuccessful responses remain
explicitly unknown and receive at most one retry. Cancellation propagates.
Invalid or inconclusive results cannot authorize resolution. Only a focused
recovery with an unused eligible verifier can seek a second opinion on an
inconclusive result.

Persist each request's bounded category, exit code and allowlisted routing
trace with the head/thread-bound assessment. Exclude raw errors, prompts,
responses, credentials and unknown trace fields. A successful retry retains the
prior failure evidence. Recovery uses the existing LLM policy and activity;
it creates no coding run, changes no workflow commands and does not renew a
historical run's budget. Exhaustion retains the existing technical stop.

## Reconciliation outcome display

Run lists and details retain the recorded execution status while showing the
separate review reconciliation outcome. List queries project the review assessment
separately while excluding the full external metadata and execution payloads.
Only no-change existing-PR coding runs extract that JSON; active, queued and
other terminal runs leave it unloaded.
A successful assessment authorizes a
resolution; only a receipt from the GitHub resolution activity confirms that
this run resolved a thread. Receipts retain confirmed thread IDs, failed count,
observed head and recording time without storing comments or rationales. Repeated
resolution calls retain previously confirmed IDs for the same head.

Pending, unavailable, inconclusive and authorized-but-unconfirmed outcomes remain
distinct. These historical outcomes neither claim current PR readiness nor grant
review, test or merge credit. The authorized agent inspection tool exposes the
same summary without changing status, retry budgets or scanner admission.

Resolution checks raw GitHub versions before mutation, then projects the captured
threads through the existing trusted-comment filter for the local receipt. The
receipt must still match the current authorized assessment at the same head. Raw
and trusted digests are not interchangeable; untrusted replies never reach the
assessment prompt or renew coding eligibility.
