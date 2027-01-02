---
parent: PAID
prefix: AUTO-PICK-QUEUE
---

# Low-Level Design: Auto-Pick Queue

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment covers the queue-seeding lifecycle for project Auto-Pick.

## Purpose

Auto-Pick turns eligible project issues into queued automatic agent runs. The
project toggle is the operator control for that lifecycle: enabling it seeds
eligible work, and disabling it stops future automatic picks and drains queued
automatic picks.
An issue does not need the project's automation label (configurable per
project via `automation_label_name`, `paid-automation` by default) when
project Auto-Pick is enabled; open issues enter the candidate pool through the
normal eligibility rules, including dependency and skip-label checks.

The additive exception is tracked under
`docs/intent/automation-activation-labels/`: when the project toggle is off,
a trusted issue-scoped activation label (`paid-automation` by default) may
still enable exactly one issue without changing the background queue
semantics for every other issue.

## Disable Semantics

Queued Auto-Pick runs are cancelled, not deleted, when Auto-Pick is disabled.
That preserves run history while removing the work from scheduler and dashboard
queue views. The drain applies to queued runs only (`status = "queued"`) so a
run that has already started executing is left to the normal cancellation and
execution controls.

Some Auto-Pick-adjacent enhancement rechecks are queued as automatic
`enhance_issue` runs by the GitHub sync path without the `auto_pick` flag set.
Those runs still belong to the Auto-Pick lifecycle for queue-drain purposes and
are cancelled when Auto-Pick is disabled. Manual `enhance_issue` runs remain
queued.

Enqueue paths may bypass broader project gates after a caller has already
established eligibility, but they must still respect the canonical
`auto_pick_enabled` switch at call time so stale sync or retry work cannot
recreate queued Auto-Pick runs after the operator turns the feature off.

## Issue-analysis cooldown gating

Auto-Pick eligibility also respects issue-level `analyze_issue` cooldowns
recorded after provider exhaustion. A failed issue that is otherwise eligible
must stay out of the candidate pool until its persisted next-attempt time,
unless the owner's issue-analysis runner configuration / runner-health context
has changed since that cooldown was recorded. Manual retries do not consult
this gate.

A needs-input label is an independent, always-on eligibility exclusion. It
applies regardless of `paid_state`, so a stale local state cannot schedule work
while a user clarification remains pending.

Category exclusion is label-based: the effective project, owner, or tenant
Auto-Pick skip-label configuration is authoritative. Titles, body headings,
and incidental issue references never create a scheduling hold. Readiness
dependencies come only from declared dependency records and authoritative
child relationships.

## Failed create_pr recovery

An issue-attached auto-picked `create_pr` failure remains an issue-owned
recovery decision. The issue computes the existing backoff, retry cap, and
operator-reset boundary before it schedules the shared retry adapter. At its
delayed claim, the adapter locks the failed run, rechecks that it is an
automatic `create_pr` failure for that issue, and delegates to the ordinary
Auto-Pick admission path. It does not mint a replacement directly, so project
pauses, labels, dependencies, trust, budget, provider caps, and queue capacity
remain authoritative at the same boundary as every other Auto-Pick run.

Rate-limited runs with an in-place recovery time stay owned by rate-limit
recovery. A recorded PR, pushed revision, observable implementation work, or
partial-closeout continuation is not fresh implementation work and is never
blindly retried by this adapter. The locked claim marks its source retried and
records the successor decision, which makes duplicate callbacks, delayed jobs,
and concurrent sweeps converge on the one admission result.

## Existing dependency cycles

Newly parsed dependencies are guarded against cycles, but a previously
persisted graph can still contain one after an older import, incomplete sync,
or a formerly unresolved cross-project reference becomes observable. Paid
reconciles account-scoped effective blocking edges after dependency changes and
through a bounded maintenance sweep. The effective graph includes resolved
cross-project references and follows the same open-state and child-to-parent
contextual-reference exclusions as readiness.

Graph discovery reads issue IDs and effective edges to calculate components.
It loads full issue records only for surviving components and downstream work. Project
and parent presentation context is batch-loaded only after a cycle survives
that calculation, for the cycle members and its downstream-held work. This
keeps filtered Inbox availability able to preserve account-wide cycle coverage
without hydrating presentation associations for every open issue in an
acyclic account graph.

The maintenance sweep pages accounts by immutable account ID. A root invocation
captures the highest account ID as its cycle boundary; each continuation keeps
that boundary and resumes after its last successfully reconciled account. This
prevents inserts during a cycle from shifting the page, so every account in the
captured range is visited once and accounts created later wait for the next
cron cycle. If coverage is unavailable for an account, the continuation keeps
the prior cursor and retries that account before advancing; the retry is
delayed by a bounded exponential backoff (one minute doubling to a ten-minute
cap) so an extended outage cannot hot-loop the maintenance queue, while fully
successful pages continue immediately. Cache versions are
bumped only after that account's reconciliation succeeds. Each page logs its
account count, duration, and object allocations for fleet-capacity monitoring.

Each strongly connected group produces one deterministic Inbox request keyed by
its members. Its occurrence is derived from the persisted dependency rows, so a
group that becomes acyclic and later recurs is a fresh occurrence even when its
members are unchanged. It shows an exact cycle path, linked projects/issues,
the count of downstream open work held by the group, and the persisted GitHub
source for each declaration when synchronization can identify it. Legacy edges
without provenance remain visible and explicitly direct the operator to inspect
the dependent issue. A run may repair one declaration only when the assessment
has exactly one supported acyclic change set, non-empty evidence, and no
material missing or conflicting intent; model confidence or one edge removal
alone never meets that threshold.
The occurrence remains until a subsequent
synchronization observes an acyclic persisted graph. A failed reconciliation is
logged as unavailable; it is not treated as proof that no cycles exist.

An authorized operator may start a cycle repair run from that Inbox
occurrence. The analysis snapshots the occurrence and effective-graph revision,
all members of the strongly connected group, and every effective internal edge;
it never limits its evidence to the displayed witness path. Starting requires
run authority on every represented project and serializes starts per occurrence
so only one queued or running analysis exists. A failed analysis, or a graph
revision change, permits an explicit fresh retry.
The MCP description and confirmation state that this bounded run may remove one
verified GitHub dependency declaration only when its repair safeguards pass, so
clients do not authorize a write while believing the operation is read-only.

The analysis uses Paid's synthetic agent-run record and `agent_harness` route.
It supplies issue titles, labels, parent context, URLs, declaration provenance,
and only issue bodies and comments admitted by the project's existing trust
boundary. Its recommendation records candidate
declaration changes, supporting and conflicting evidence, resulting graphs, and
an acyclicity determination for each candidate. Paid derives each expected
resulting graph from the snapshot and the structured removals or endpoint
corrections, rejecting unaccounted edge changes before checking acyclicity.
Missing local provenance is not itself disqualifying: before a write Paid
re-fetches the trusted source and proceeds only if it uniquely locates
the exact declaration. It rechecks the SCC occurrence, source identity, target,
authority, and resulting graph before writing only that GitHub declaration.
It never changes local dependency rows to simulate success. A write is
`pending_sync` until ordinary synchronization confirms an acyclic persisted
graph. When ordinary synchronization parses the repaired declaration source,
it queues the pending run for local graph confirmation, never as a second
GitHub mutation; a changed persisted cycle and stale, ambiguous,
unauthorized, failed, and still-cyclic outcomes stay held with diagnostics. A
confirmed repair clears the occurrence while the run remains available in
normal history.
If cancellation races with a successful GitHub write, the cancelled run retains
the `pending_sync` repair outcome and source details. Ordinary synchronization
may requeue that outcome only for local confirmation; it never repeats the
GitHub mutation.

For projects that delegate routine dependency repair, detection also starts the
bounded analysis automatically. Every cycle-detection reconciliation point —
ordinary dependency parsing, issue synchronization, and the maintenance sweep —
offers newly detected cycles to the automatic start. Consent is project policy,
never inference: the effective policy of every project represented by the
occurrence must delegate the bounded `repair` action under a current,
non-legacy decision (the rollout guard's legacy path permits nothing here), and
one identified actor — the posture's selecting user or the project owner — must
hold run and issue-mutation authority for every represented project, so a
cross-project cycle is never started from one project's setting alone. The
scheduled run is the same operator-started bounded run with an automatic
trigger; every analysis, repair, write, and confirmation safeguard applies
unchanged. Retries and cost stay bounded structurally: exactly one automatic
attempt may exist for an unchanged occurrence regardless of outcome (a failed,
cancelled, or completed analysis is never automatically retried, and a
pending-sync confirmation is resumed only by ordinary synchronization), a
changed graph is a new occurrence that earns one fresh attempt, and recurring
occurrences of the same cycle fingerprint are capped after a small fixed
number of automatic runs so a flapping graph cannot drive unbounded spend. A
cycle that cannot be repaired without a human decision therefore stays an
actionable Inbox occurrence with its recommendation, and manual start remains
available wherever policy does not delegate it.

The recommendation analysis itself is read-only. In addition to the bounded
automatic attempt above, an operator may separately select a supported
declaration removal from a completed analysis. That action requires current
issue-mutation authority and uses the trusted human GitHub client only while
the persisted graph and live declaration still match the reviewed evidence.
Missing, ambiguous, or changed declarations stop for operator action; later
synchronization remains the authoritative confirmation that the cycle is
resolved.

The Inbox occurrence explains itself before it offers an action. Its header
names the blocked work — how many issues wait on each other in the loop and
how much downstream open work is held — and, before any analysis exists, it
states Paid's recommendation (one bounded repair analysis) and that a
qualifying analysis run may edit one verified GitHub dependency declaration.
Every action says what it does and appears only when the backend will
perform it as described: a status check only navigates to the run; starting
an analysis may change GitHub (the start action and its confirmation both
say so); confirming a pending repair only re-checks the synchronized graph
and never edits GitHub, and that confirm action appears only when the
recorded completed run for the current occurrence can be resumed for the
read-only confirmation — a cancelled run with an applied repair instead
waits for the synchronization that requeues the confirmation automatically,
and a run left stale by a re-occurred cycle falls back to the fresh-analysis
path. A stopped automatic repair offers no start action, because the
completed analysis for the unchanged occurrence blocks queueing a duplicate;
its next action directs the operator to a manual GitHub edit until
synchronization changes the cycle. Each repair state the detail can present —
queued or running, safe repair awaiting synchronization, confirmed repair,
ambiguous recommendation, stopped automatic repair, stale analysis graph,
failed run, and unavailable evidence coverage — carries its own status line
and next action. After a
completed analysis the recommendation renders as readable fields: summary,
each proposed source → target declaration change with its declaration
source, supporting evidence, tradeoffs, missing or conflicting intent, and
the expected resulting graph; the raw analysis and coverage objects stay
inside collapsed technical detail. A manual repair action names the exact
declaration it would remove and the source issue or comment carrying it,
shows a reviewable before/after of that single declaration, and requires an
explicit confirmation naming the declaration; submission keeps the live
authority, occurrence, and graph rechecks above. The complete strongly
connected cycle group appears once: every affected issue is listed once and
every effective dependency declaration is nested under its source issue, so
overlapping cycles cannot hide work or declarations behind a single witness
path. Per-edge declaration links and diagnostic identifiers (occurrence,
fingerprint, edge ids) remain in expandable detail, the affected-work count
stays visible, and the group stays readable on narrow screens.

Each cycle-group issue also carries its own title, current labels, and (when a
parent issue is linked and its project is within the viewer's authorized
project set) the linked umbrella issue's number and title — all read from
already-synced local issue data, so judging which declaration is wrong never
requires opening every linked issue on GitHub first. An unlinked or
not-yet-authorized parent simply omits umbrella context rather than failing the
detail. The Mobile API cycle payload (`Api::V1::InboxEntrySerializer`) exposes
the witness path, edge, and umbrella context so API and agent clients can
inspect the same underlying cycle group the web Inbox renders.

## Tier-infeasibility gating

Before joining model-selection history to the full candidate relation, check
whether the project has any model selections. Without history, no candidate
can have an infeasible pinned tier; avoid planning the nested eligibility
query. Scope this check through the run's project and repeat it on every call.
Projects with history retain the existing candidate-restricted latest-tier
lookup. The final eligibility relation and dequeue guards remain unchanged.

Issues whose most recent model selection pins a tier no enabled runner can
satisfy stay out of the candidate pool (#4093). The latest selection predicts
the tier the next run would pin — selection inputs are deterministic per
issue — so without this gate Auto-Pick keeps creating runs that fail dispatch
with `NoTierCapableRunner`. Feasibility is re-derived from live runner
configuration via `Runners::TierCapability` on every pass, so the exclusion
clears itself once a capable runner is configured; the dispatch-time tier
filter remains the final gate (AUTO-PICK-QUEUE-011, RUNNER-FALLBACK-010).

Feasibility is resolved over the whole `LlmModel::TIERS` catalog rather than
over the tiers candidate issues happen to have pinned, which lets the pass skip
the `model_selections` lookup whenever every catalog tier is satisfiable
(#4556). Because feasibility depends only on the owner's runner configuration,
`Runners::TierFeasibility` resolves it once per owner for a pass and reuses it
across that owner's projects, so a dashboard with many Auto-Pick repos does not
re-read runner configuration per repo. The memo lives only as long as the pass:
nothing persists, and every new pass re-derives feasibility from live
configuration.

## GitHub-open authority and visibility

An issue that remains open on GitHub is never removed from Auto-Pick merely
because Paid has reached an internal workflow state. Candidate selection and
the project issue lifecycle use the same state-neutral scope, so
`recommend_close`, `manual_review`, `needs_input`, `completed`, `analyzed`, and stale
`in_progress` rows remain actionable when no other guard applies. Active runs,
open dependencies, explicit label controls, pauses, and the durable
no-code-required / merged-PR safeguards remain separate guards.
`analyzed` is deliberately absent from the non-blocking dependency and
subissue states: a closeout audit pending from an open, draft, or merged
non-closing source PR cannot satisfy downstream work solely because sync
repaired its bookkeeping.

The project issue list displays each issue's Paid state beside its lifecycle
badge. The dashboard's eligibility breakdown continues to report the actual
guards that exclude open issues, so a workflow-state drift cannot become an
invisible block.

## Epic umbrella acceptance audits

The `epic` label identifies an umbrella issue; it is not an Auto-Pick hold by
itself. An open umbrella becomes runnable only when the existing authoritative
child and dependency relationships are resolved. GitHub sub-issue links and
explicitly declared child/dependency relationships are authoritative; Markdown
checkboxes, titles, and incidental issue references are not readiness signals.
A dependency edge from a child to its own parent is a contextual parent
reference rather than a prerequisite — the umbrella's sub-issue machinery
already governs that work in the other direction, so treating the edge as
blocking would deadlock the pair.

When it becomes runnable, the agent performs a final acceptance audit against
the approved RDR/HLD/LLD/EARS and the issue's acceptance criteria. Closed
children are evidence of completed work, not proof of conformance. The audit
may make bounded corrections and documentation updates, or create focused
blocking children for gaps and leave the umbrella open. A no-code-required
outcome remains visible on GitHub and follows the ordinary closure policy.

An umbrella that has already completed an audit is not repeatedly re-picked.
If that audit creates child or dependency work, however, its terminal
no-code-required or merged-PR guard is lifted after that newly linked work
resolves, permitting one subsequent audit. Ordinary implementation issues keep
their terminal safeguards. Project, effective-owner, and tenant skip-label
overrides remain authoritative: operators who deliberately configured `epic`
as a skip label must remove it from that effective override to enable audits.
Later metadata updates to work that predated the terminal audit do not count as
newly linked work and cannot re-arm the umbrella.

The re-arm comparison uses the *resolution* timestamp of the prerequisite —
the time the open -> closed transition actually happened — rather than the
link timestamp. Mid-run link races can stamp `parent_issue_linked_at` before
the audit's terminal stamp even when the audit itself filed the work; without
the resolution-timestamp comparison the umbrella stays stranded forever.
`issues.closed_at` is stamped on the open -> closed transition and stays
untouched by later label/comment syncs (unlike `updated_at` and
`github_updated_at`, both of which move on unrelated writes), so label edits
on long-closed prerequisites do not move the resolution timestamp either.
For legacy rows the comparison falls back to `parent_issue_linked_at` (for
children) or `issue_dependencies.created_at` (for dependencies), so the
audit-filed-mid-run case still re-arms after the linked work resolves.

## Partial merged implementations

A merged implementation PR is normally terminal evidence for duplicate-work
prevention, not evidence that its source issue is complete. When the completion
workflow's semantic assessment records an explicit partial outcome, Paid stores
the time the issue was parked for assessment, the merged PR number, and an operator-visible reason on
the source issue. The assessment uses `agent_harness`; scheduler code does not
infer semantics from a PR title, body, or closing-reference syntax.

The semantic assessment runs asynchronously in
`Issues::AssessPartialCompletionJob`. The GitHub poll activity only persists
the generic parking state (manual review with a dependency-blocked reason) and
queues the assessment job per issue with a merged source PR and its parking
time; the poll's
`start_to_close_timeout` budget is therefore not consumed by a synchronous
LLM round trip per blocked row, and a slow harness cannot fail the whole
sync. The job records partial columns only on an explicit `partial: true`
verdict and clears them only on an explicit `partial: false` verdict. A
transient nil assessment (harness error, timeout, malformed JSON) leaves
existing partial-completion evidence in place, so a stranded issue cannot
lose its re-arm data to transport noise. Queue admission consumes only the
durable verdict the job records.

The stored outcome permits the same bounded re-arm used by an epic audit: an
authoritative child or dependency must resolve strictly after the issue was
parked for assessment. Capturing that baseline before the asynchronous LLM
round trip ensures a prerequisite that resolves while the assessment runs can
re-arm the issue.
The scheduler consumes only the stable resolution timestamp and the persisted
outcome, so repeated webhooks, polling, concurrent schedulers, and unrelated
sync writes cannot continuously requeue the issue. Existing queue uniqueness
and dequeue admission remain the final exactly-once protection.

The partial-completion re-arm's eager path mirrors `child_times`'s PR
exclusion by skipping the `partial_completion_parents` branch when the
closing child is a pull request, so a closing tracking PR alone does not
re-arm the parent and waste an admission that queue admission would deny
anyway.

Authoritative prerequisite resolution covers every prerequisite graph the
scheduler already reads for readiness: local `IssueDependency` rows whose
target is a same-project issue, `parent_issue_id` children, and external
owner/repo#N dependencies whose target issue is observable in another
project of the same account. The external case joins via
`IssueDependency.external_resolved_for_account` (the same join
`Issue.ready_for_work` already uses for cross-project blocking), so the
partial-completion re-arm stays consistent with the model's blocking rule.
The matching target issue's `closed_at` is the stable resolution timestamp;
external targets whose target project is not synced into the account, whose
target issue is not yet synced, or whose target remains in an open blocking
paid_state contribute no resolution timestamp and therefore cannot re-arm the
source.
