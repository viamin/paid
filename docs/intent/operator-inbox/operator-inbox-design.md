# Design: Operator Inbox

## Planned exploration entry

[RDR-069](../../rdrs/RDR-069-question-centered-chat-exploration.md) adds an
opt-in entry from clarifying questions to persistent contextual chat. The
[question-exploration segment](../question-exploration/question-exploration-design.md)
owns conversation, diagram and partial-answer behavior. Existing Inbox
actions remain in this segment; opening chat or commenting on a diagram does
not resolve an Inbox item. Approval-specific feature entries apply to the
approval-gated policy; confidence-driven entries explain issue readiness and
completion dependencies under RDR-071 instead of requesting Mark approved.

> Segment: operator-inbox · Status: implemented
> Specs: [operator-inbox-specs.md](operator-inbox-specs.md)

## Problem

Paid already pauses work in multiple human-in-the-loop states, but the UI
surfaces were fragmented:

- clarifying-question issues lived in the dashboard needs-input queue
- planning approvals lived on a separate plan-reviews page
- each surface had its own navigation and selection model

That violates the high-level design tenet "No silent stops": when automation
waits, operators need one place to see what is blocked, why it is blocked, and
what action clears it.

## Approach

Introduce a small typed inbox abstraction that merges human-actionable queue
entries into one responsive page.

1. `Inbox::Queue` collects inbox entries the signed-in user can act on.
2. Each entry declares a `kind`, the project/issue context, waiting timestamp,
   and the payload needed to render its detail pane.
3. The inbox renders at `/inbox` and `/inbox/:entry_id`:
   - a desktop split-pane layout with the queue on the left and detail on the
     right, both halves going through the shared
     [`list-detail-layout`](../list-detail-layout/list-detail-layout-design.md)
     shell (`grid gap-6 lg:grid-cols-[22rem_minmax(0,1fr)]`, `22rem` list pane,
     shared pane chrome, shared empty state, shared active-row treatment)
   - an asynchronously loaded first detail on the collection route, without
     delaying the list response
   - a mobile master-detail flow where the member route opens the detail pane
   - a neutral `Waiting —` label when a legacy entry has no waiting timestamp
4. Existing action endpoints stay as the mutation surface:
   - clarifying-question answers still post through
     `Projects::ClarifyingQuestionsController`
   - planning approvals/rejections/revisions still post through
     `PlanReviewsController`, which signals the Temporal workflow

Technical blocks are action-required entries, not clarifying questions. Their
persisted remediation payload names the current owner or external prerequisite
and the release condition; it does not ask an operator to remove a label or
retrigger unchanged work.

The shared two-pane shell, pane chrome, empty state, and active-row treatment
(`LIST-DETAIL-001`–`LIST-DETAIL-006`) are not inbox-specific — Chat
(`/chat`, `/chat/:id`) renders through the same shell. The Inbox keeps its
own route-based mobile flow (`OPERATOR-INBOX-003`) and its own
`inbox-master-detail` Stimulus controller; only the layout rules move to the
shared pattern.

## Selected-entry links

Each selected detail exposes a visible, keyboard-accessible **Copy link to
this item** action. It copies the canonical Inbox member URL for the selected
entry, preserving the active list filters but never using a Turbo-frame,
supplement, or history URL. This makes the asynchronously selected first entry
shareable even while the collection route remains in the address bar. Selecting
a different row promotes its member navigation into browser history while
preserving the split-pane list and its scroll position where Turbo supports
that restoration. A copied member URL remains subject to the entry's normal
tenant and owner visibility checks; an unavailable entry follows the existing
safe fallback to the filtered collection rather than rendering its detail.

## Request cost

Merge-approval queue, count and availability reads batch current recovery policy
and state for their candidate PRs once per request. They share the same
presentation predicate; technical stops do not add a query per row. These
request-local snapshots cannot authorize a merge: the final provider boundary
continues to reread uncached policy and state.

The collection response renders the queue and filter controls before the
selected detail loads through a separate eager Turbo Frame, so progress,
actions, and history never hold up the first list response. The eager loading
mode allows a row click to replace the in-flight first-detail request rather
than race with it. A selected detail renders its local actions before a
separate lazy history frame loads when its section enters the viewport.
History requests recheck current entry visibility and may reuse a short-lived,
per-subject Rails cache entry for the read-only timeline. Cached history can lag
recent run or external events briefly; new Paid-owned history writes invalidate that
item's cache. Actionable state, permissions, and entry membership are always
checked against current records and are never served from that cache.

Inbox detail-frame requests resolve only the requested entry through its
lane's existing visibility and admission rules and render only `inbox-detail`.
They do not build filter availability or render the queue. Invalid, resolved,
filtered-out, and unauthorized entries return to the filtered inbox with a
full-page navigation that refreshes the list, filters, and empty state.
Interactive-chat authorization performs one targeted lookup itself, retaining
the current lane policy and membership checks without repeating a controller
lookup.

## Bounded clarifying-question lists

The high-volume clarifying-question collection uses a page projection rather
than constructing the heterogeneous queue and slicing it in the controller.
It reads ordered issue candidates in fixed-size batches, retains entry payloads
for at most one candidate batch at a time, and discards entries from preceding
candidates while advancing to the requested page.
The page and heterogeneous queue share one scope filter for personal removals
and phase relevance, then apply the allowlisted search to the scoped entries.
The scan also tallies matching projects for filter availability, so governed
availability excludes this lane from its heterogeneous queue build. This leaves
a deliberately lightweight linear candidate scan; it bounds retained entry
payloads, not database work. Page links preserve the existing filters and sort
order, and a page beyond the end returns to the preceding reachable page rather
than making earlier actionable work unreachable.
Full unfiltered renders derive filter availability from the queue already
built for the request. Closeout entries carry their computed status through
to the detail pane and assessment so rendering does not repeat admission or
terminal-evidence queries.
GitHub-only context and enhancement-comment links load in a separate lazy
Turbo Frame after the local detail and its actions have rendered. That request
rechecks current queue membership and returns an empty frame for stale entries.

## Selected-detail action area

Every selected Inbox detail projects its form action controls and explicitly
designated navigational actions into one sticky action area immediately below
the detail header. The projection reuses the rendered controls rather than
creating alternate endpoints or policy decisions: a toolbar form control
activates its original submitter, while a navigational action remains an anchor
with the original navigation attributes. Existing authorization, confirmation,
loading, Turbo, and error behavior therefore remain authoritative. Contextual
references such as linked issues and evidence records remain only in the detail
body unless they are explicitly designated as item actions, preventing
record counts from expanding the action area. Detailed form fields and
explanatory content also stay in the detail body; when an action requires
input, browser validation and focus continue to lead the operator to that
existing form. The action area wraps at narrow widths and remains keyboard
accessible while the selected detail pane scrolls on desktop or the document
scrolls on mobile. Shared card clipping must not introduce a mobile scroll
ancestor that traps sticky positioning. Long labels and unbroken
declaration URLs wrap inside both the projected action and its original form
control; clipping an oversized control inside a pane is not readable wrapping.

## Detail progress projection

For an issue-backed selected detail only, `Inbox::ProgressProjection` returns
an ordered, typed lifecycle contract. The contract names design approval,
proposed-test review, implementation, code review, owner approval, and merge
as distinct milestones and gives each a state, source evidence, and exact next
action where known. A project mode makes a milestone applicable; it does not
turn any other approval into proof of completion. In particular, an approved
open PR in a manual-merge project remains at the merge milestone.

The projection reads persisted feature-intent approval revisions and every
linked feature intent's design PR heads, current PR phase/head and TDD verdict
state, and the current head merge assessment. The scanner records the PR head
beside each test-review verdict and persists the merge assessment with its scanned PR head; missing
assessment/head evidence is `unknown`; a head or design-head mismatch is
`stale`; historical approvals never become current by inference. Linked design PRs explicitly mark proposed-test review
and implementation as not applicable. API detail and Inbox contextual chat use this same service. List
serialization, queue construction, and the badge deliberately do not invoke
it, avoiding per-item GitHub calls or evidence queries.

## Workflow milestones

Selected `merge_approval`, `escalated_pr`, and `test_review_pending` pull-request
entries project persisted workflow evidence into a typed milestone contract
shared by the detail pane, API, and contextual chat. Other issue-backed lanes
omit that projection because they do not represent this review-and-merge
workflow. The compact strip names each stage and its textual state; expandable
milestones carry reason, revision, actor, exact action, and the relevant GitHub
surface. The projection is selected-entry work only, so Inbox rows and counts
retain their bounded local queries and make no remote calls. It explicitly
represents manual merge as a current human action after approval rather than
treating an approval as a merge. A pending test-review lane shows its gate before
implementation in either TDD mode; otherwise projects outside strict mode show
the stage as not applicable. Linked approval-gated feature designs appear only
when applicable.

The workflow presentation delegates approval and review facts to the existing
revision-aware `ProgressProjection`, retaining explicit approval-gated feature
requirements even outside human-led project mode; entry-specific recovery/test-review
context can add a blocking action but cannot manufacture completed evidence.
Supported PR details render the workflow component once instead of also
rendering the older flat progress panel. The `completed` workflow spelling is
retained for API compatibility with the progress contract's `complete` state.
All source evidence is retained in each disclosure, and responsible-role text
is descriptive rather than a new grant. Multiple current actions are exposed
in `current_actions`; the existing `current_action` remains its first entry for
compatibility. Only a sole current disclosure receives `aria-current`.
Native disclosures are keyboard operable, begin collapsed, and wrap revision
identities and milestone cards within narrow panes. External links retain the
existing GitHub URL allowlist and safe new-window attributes.

## Durable subject history

Inbox entries remain derived views, but their detail panes expose a bounded
timeline keyed to the stable project plus GitHub issue/PR number (or feature
identity), never the transient Inbox entry ID. The timeline combines safe local
run records with an append-only Paid transition ledger. Ledger writes dedupe a
producer event key, record the actual actor/source, completion result and
revision/evidence link when known. A failed run remains historical evidence and
does not alter a newer successful run or current policy state. History is
loaded only for a selected detail; list and badge queries do no history or live
GitHub work. Each issue stores the earliest timestamp from which Paid observed
its subject for this ledger. History remains incomplete when that boundary is
later than the subject's GitHub creation, even after newer events arrive; a
backfill can move the boundary only when it supplies the missing interval. API
detail reads accept a history-specific limit and cursor so clients can advance
the bounded timeline independently of Inbox-list pagination.

The action-history header projects compact, known counts from the same durable
sources: agent-run rows provide processing attempts, the retry-abandonment
counter provides distinct retry-lane appearances, and item-occurrence-keyed
ledger return events provide other recorded returns. Retry-lane ledger events
are excluded from that additive count because the counter already represents
them. A repeated return is emphasized
in the header. When the coverage boundary is incomplete, the header labels its
figures as known rather than filling in older activity; token-budget failures
remain attempts unless a durable return source records a separate appearance.

The PR scanner carries an explicit latest owner-review record, including its
reviewed revision, to the same persistence boundary as its merge assessment.
It never derives an owner-approval event from a blocker-free assessment, so
self-authored and bot-authored exemptions cannot masquerade as reviews. Owner
approval, manual-merge pending state, and approval invalidation are separate
events; reapproval of a newer revision therefore remains visible after the
invalidated attempt. Scanner replay of the same assessed revision is
idempotent.

Issue-backed lanes retain their project joins when project predicates or
ordering require them, but preload projects separately. This keeps one shared
project object per project while preventing a project audit-history payload
from being selected into every issue row. The optimization is representation
only: lane membership, ordering, phase relevance, and personal-removal
semantics remain unchanged.

The feature-decision lane retains its project authorization join and separately
preloads its project, approver, decisions, design PRs, and linked-task readiness
inputs. Joining those collections together multiplies intermediate rows and
widens the projection even when no feature is actionable. Separate batch loads
preserve the complete readiness assessment without repeating project audit data
or multiplying collection rows.

## Entry Kinds

### `traceability_gap`

Durable reconciliation findings are operator decisions, not proof that an
implementation is absent. One shared actionability rule
(`DesignArtifactFinding.actionable_findings`, reused from
`ReconcileDesignArtifacts::Result#actionable_findings`) governs the lane list,
detail and direct links, badge count, filter availability, and the supported
API surfaces: only findings implying a concrete human action belong in the
lane. Informational deferred-state findings — intentionally draft, deferred,
superseded, or historical artifacts — are persisted for inspection but never
become Inbox work merely because those statuses were discovered; a separate
concrete human decision surfaces through its existing action path. The detail
pane names whether the finding is an unlinked document, potentially missing
or partial work, stale metadata, or unavailable coverage. It shows the pinned
artifact/revision, last successful coverage, candidates/evidence, and direct
GitHub artifact link. Operators may link verified existing work, defer, or
dismiss with a reason; each decision is revision-checked, records its actor
and provenance, removes the item from the unassigned queue, and remains
pending until reconciliation verifies resolution. Unverifiable coverage is an
access/coverage problem, not a traceability gap: list, detail, and API copy
name the known cause and the retry/access recovery instead of proposing new
implementation work, and the entry is platform-owned so a disabled coding
phase can never hide it.

Chat remains an optional contextual aid. It does not replace a decision and
does not make a repair, approve a design, or change main.

### `clarifying_questions`

Backed by `Dashboard::NeedsInputQueue`, preserving the existing project
visibility and question parsing rules. The inbox wraps each queue row with a
typed entry, constructs selection links through one shared helper, and
distinguishes issue-backed vs. PR-backed rows with a secondary badge and
GitHub-link label (`View Issue` / `View PR`) so future PR-specific inbox kinds
reuse the same presentation rules instead of forking them.

Producer-side note: the inbox and answer form now support PR-backed records
end-to-end when the record already has parseable clarifying questions in its
body or persisted `needs_input_questions`. As of August 26, 2026, the shipped
question-producing flows remain issue-centric: `enhance_issue` and
`create_feature` persist clarifying questions for issue records, and
`FetchIssuesActivity` still skips PR rows in the enhancement recheck /
questionless-repair paths. That producer gap is intentional follow-up work, not
an inbox rendering constraint.

When the operator opens a clarifying-question entry from the inbox,
the answer flow resolves queue membership and next-entry traversal from
`Inbox::Queue` filtered to `clarifying_questions`, so PR-backed records keep
the same continuation behavior as issue-backed records.

The entry payload also carries the agent-authored context that surrounded
the numbered questions in the latest enhancement comment — the
"Current Context" section plus the prose that introduced the
`## Clarifying questions` heading — as `context_markdown`, surfaced by
`ClarifyingQuestions::Load#context_markdown` fetching and memoizing
`issue_comments` in the separate supplementary request. The inbox detail pane
(`OPERATOR-INBOX-011`) renders that markdown in a collapsed native `<details>`
disclosure after the question and answer control on every viewport, via the
shared `shared/markdown_text` partial in block mode. This keeps the decision
surface first while retaining keyboard and screen-reader access to context.
The panel hides gracefully when no context is fetchable (no GitHub
credential, transient GitHub failure, or questions sourced from the local
`needs_input_questions` snapshot rather than a fetched comment); the
existing `View Issue` / `View PR` link remains so the operator can still
read the comment directly on GitHub.

Clarifying-question payloads normalize both legacy strings and structured
records. A structured record has `question`, `choices`, `choice_type`,
`recommendation`, `rationale`, `examples`, and `evidence_references` fields.
`choice_type` retains the single- or multi-answer semantics represented by the
enhancement comment markers. The Inbox never
derives a recommendation from a legacy string: only an explicitly supplied
recommendation accompanied by evidence references is shown. Rationale,
examples, and references stay in a collapsed disclosure; the short question,
choices, and existing freeform answer route remain the primary interaction.

### `plan_review`

Backed by `DecompositionDecision.open_plan_reviews`, scoped through
`PlanReviewPolicy::Scope`. The entry payload includes the proposed task list so
the inbox detail pane can show the breakdown and submit approve/reject/revise
actions without leaving the inbox.

### `action_required`

Backed by `NotificationPolicy::Scope.new(user, Notification).resolve
.active.blocking`, not by a separate inbox table. This kind covers work that
has halted and cannot self-resolve, so the persisted notification itself is
the source of truth for both bell badging and inbox derivation.

Status/history notifications that are non-blocking remain inspectable through
the notification surface but do not become Action Required work or contribute
to its badge. In particular, automatic code-scanning verification waits are
evidence status, while code-scanning credential and configuration failures
remain blocking because an operator must correct them.

The entry payload carries the source notification, the related
project/issue/run context when it can be derived from the subject, and
remediation guidance from notification metadata (`recommended_action`, plus
optional `remediation_steps` / `remediation_context`). The detail pane always
renders the notification description inline. When `recommended_action` is
absent, the description is also the entry summary. `Notifications::Publish`
rejects a blocking notification that has neither a non-blank description nor
remediation guidance, so every Action Required entry has meaningful context.

### `merge_approval`

Backed by the PR scanner's persisted current-head policy snapshot on `Issue`.
The scanner assesses human-led projects even when automatic merging is off;
that assessment never authorizes an automatic merge. The inbox surfaces an
approval-only result (`owner_approved` and/or `reviews_fresh`) with no
`not_evaluated` blockers as review/re-approval work. For auto-merge-off
projects, it also surfaces a fully clear assessment as a manual merge decision,
unless the pull request has a trusted per-PR auto-merge activation: that PR is
automatically managed and must not race or misdirect an operator with a manual
decision. The structured `paid-hold-review` lane still takes precedence.
Red or pending CI, merge conflicts, unresolved review threads, dependencies,
or policy checks remain machine/blocker state rather than Inbox noise. The
detail pane reuses the standard PR badge and GitHub-link conventions and
directs the operator to GitHub for the supported human action.
Draft execution failures are technical-recovery work, not merge decisions, and
therefore never enter this lane. Their owner and release condition remain in
the technical-recovery projection; an explicit `paid-hold-review` remains an
independent merge-approval request. For manual-merge projects, the guidance states explicitly that
an approval does not clear the Inbox item; the operator must merge or close
the PR on GitHub after review.
Candidate PRs preload their parent issue alongside their project, so building
the lane stays constant in database queries as its entry count grows.

When a terminal `create_pr` run has already published an open draft PR,
failure finalization parks the source issue in `manual_review`. That existing
lane is the technical-recovery projection: selected detail and API responses
identify the draft PR and recorded head, retain the sanitized stop reason,
state that review readiness requires a successful recovery run and verified
current head, and link to the failed run where the operator can inspect or
retry it. After a retry queues, the same projection retains the terminal stop
evidence and links to the active replacement run until recovery finishes.
Parking the source prevents ordinary failed-issue admission from
starting a competing PR attempt. It also coordinates the source and PR
projections: the source owns execution recovery while only an explicit
`paid-hold-review` can independently put the draft PR in `merge_approval`.
When the PR becomes ready or closes, resolve matching source holds through the parent link
and same-project failed/retried `create_pr` runs. A missing parent link
does not preserve a completed recovery hold. Clear only the matching recovery
reason; retain unrelated holds, PR decisions, and failed-run history. Read the
current endpoint under the PR row lock, then lock source issues in primary-key
order before clearing a hold. Failure finalization locks/reloads its source
before deciding state, so a newer independent hold wins. Ownership requires an
exact canonical reason from a same-project terminal/retried producer, including
sanitization and truncation; matching prose prefixes do not authorize cleanup.

### `escalated_pr`

Backed by `Inbox::EscalatedPullRequests`, which accepts `Inbox::Queue`'s
authorized project IDs and applies them to its existing escalated-PR query
rather than materializing other authorized projects' blocked PRs for an
in-memory filter. Selected-entry requests — the detail frame and full-page
shows alike — also pass their parsed record ID to the same loader, so a stale
escalation link performs one bounded authorized lookup before its redirect
instead of materializing every matching blocked PR. Like every other Inbox
kind, it is account+owner scoped
and independent of auto-pick eligibility (`INBOX-FOUNDATION-006`).

The entry payload carries the `Inbox::EscalatedPullRequests::Entry` as its
`record`, so the detail pane shows the same reason, tripped counters,
`last_progress_at`, and operator-paused indicator the dashboard panel shows —
one query, two surfaces, no duplicated blocked-PR logic. The detail pane offers
the same `unblock_escalation` action (`PullRequests::Unblock`,
`PR-ESCALATION-014`) the dashboard panel offers, for every escalation reason
except `awaiting_approval`; that reason denotes an unanswered human gate, not
agent failure, so its entry directs the operator to re-approve on GitHub
instead (mirroring the `merge_approval` kind's re-approval copy) rather than
offering a clearing action that does not apply.

A single kind covers all five escalation reasons rather than splitting
`awaiting_approval` into its own kind: the only behavioral difference is which
action the detail pane offers, which the entry already branches on by reason,
the same way `unblock_confirmation_text` already does for the dashboard panel.
Splitting into two kinds would add a nav filter and count-badge distinction for
one copy difference.

Because the entry is derived from `pr_review_phase` directly rather than a
separate notification, an `awaiting_approval` escalation does not vanish from
the inbox when a PR crosses from `ready` (where it may already have been a
`merge_approval` entry, if blocked only on approval) into `escalated` — it
just changes kind. This closes the gap the dashboard-only surface left: before
this kind existed, that transition silently dropped the PR from the Inbox and
its nav badge at the exact moment it became more urgent.

### `retry_limited`

Backed by `Issue#runner_retry_abandoned_at` directly (the same column the
runner-retry-cap path writes via `Issue#abandon_due_to_runner_retry_cap!` and
the push-permission path writes via `Issue#abandon_due_to_push_permission_rejection!`,
which share an abandonment gate but encode different causes). The Inbox is the
sole operator surface for these abandonments: the Dashboard does not duplicate
the lane. The HLD tenet "No silent stops" requires the system to surface *that*
automation stopped, *why*, and *what clears it* the same way it surfaces
`manual_review` (#3902).

The query is `paid_state`-agnostic (the abandonment gate is independent of
`paid_state`), so it filters on `runner_retry_abandoned_at IS NOT NULL` and
`github_state = "open"` only. It reuses the same account+owner visibility
(`INBOX-FOUNDATION-006`), independent of auto-pick eligibility, that every
other Inbox kind uses.

The entry payload carries `runner_retry_abandon_reason` as the summary and
distinguishes `push_permission_abandoned?` (prefixed `Push rejected:` — the
GitHub App installation token lacked the permission) from the runner-retry-cap
case in the list and detail views via the Push Blocked vs Retry Cap badge
split. `waiting_since` is
`runner_retry_abandoned_at`; both producers stamp the timestamp on
abandonment, so there are no legacy nulls to worry about. The clearing path is
the existing `clear_runner_retry_abandonment!` (called from
`RunAgentActivity` after a successful non-PR runner or from `AgentRun#complete!`
after PR publication), the same producer the abandonment
flag already has — no inbox-side controller change is needed, just the cache
invalidation that `Issue#inbox_count_cache_invalidation_needed?` adds for
`saved_change_to_runner_retry_abandoned_at?`.

The detail pane offers a link to the GitHub issue/PR (the operator needs to
read the failure surface anyway) plus a per-project "Start manual run" hint
pointing at the project's runs page. The operator-facing action is the existing
`clear_runner_retry_abandonment!` path on a successful manual run, so there is
no new endpoint to introduce — the kind exists to make the abandonment
discoverable, not to invent a new clearing workflow. The entry leaves the lane
when `clear_runner_retry_abandonment!` runs (on a successful manual run) or
when the underlying GitHub issue closes; both transitions are already covered
by the cache invalidation `saved_change_to_runner_retry_abandoned_at?` adds to
`Issue#inbox_count_cache_invalidation_needed?`.

Each abandonment increments `runner_retry_abandonment_count`, which survives
the flag-clearing cycle. The retry-limited row and detail pane render that
count minus one as a lightweight return signal (a "×N returns" badge) beside
the existing reason badge, so an operator can distinguish a first stop from a
recurring one without changing the Push Blocked or Retry Cap semantics — the
first abandonment has no badge, a second shows "×1 returns", and so on. The
detail pane also opens the existing interactive
Inbox chat route when `InteractiveChatAccess` permits it. Its active-chat key
remains the retry-limited entry ID, so reuse is per user and Inbox kind; its
title names the repository, issue/PR number, and reason (`retry exhaustion` or
`push blocked`). The persisted Inbox metadata and the existing `agent_run_output`
context section give that investigation access to the abandonment snapshot and
recent run logs without inserting either into the chat prompt by default.

Clearing the abandonment (either path) also stamps
`runner_retry_failure_window_reset_at` so the per-provider failure counts that
tripped the cap stop counting attempts recorded before the clear
(`OPERATOR-INBOX-002G`, issue #4092). Earlier, `clear_runner_retry_abandonment!` only cleared the flag and
deliberately left the windowed failure counts alone — correct for the
automatic path, where a success proves the providers work again, but a poor
outcome for an operator's explicit "Re-enable": re-dispatch would find every
provider still over the cap from the same stale failures and re-abandon the
issue on the next pick, with no new information gathered. Resetting the
window on every clear fixes the operator path and is a no-op for the
automatic path, since the successful run that triggers it always post-dates
the reset.

### `manual_review`

Backed by `Issue#paid_state == "manual_review"` directly, the same way
`clarifying_questions` and `escalated_pr` derive from state rather than a
separate notification. Before this kind existed, `manual_review` was a hard
automation stop with no inbox lane, no dashboard panel, and no notification —
the HLD tenet "No silent stops" requires the system to surface *that*
automation stopped, *why*, and *what clears it*; a project's whole dependency
graph could sit parked behind a `manual_review` root for days with zero
operator-visible signal (issue #3788).

The entry payload carries the issue's `manual_review_reason` (the message
`IssueEnhancements::StopForManualReview` was given, or the equivalent
round-limit copy when `EnhanceIssueActivity` sets the state directly without
going through that service) as its summary, and `manual_review_started_at`
(falling back to `updated_at` for legacy rows predating the column —
`ISSUE-ENHANCEMENT-012`) as its waiting-since timestamp. When durable
enhancement provenance selects it, the detail pane offers a "Start enhancement
run" action that queues a manual `enhance_issue` run. The queueing transitions
the issue out of `manual_review` in the same transaction, so the entry leaves
the queue and badge at queue time. The existing `sync_manual_review_started_at`
callback clears the lane columns on exit and bumps the badge cache version.

When the parked state still has clarifying questions stored — preserved by
`EnhanceIssueActivity` when the terminal round's comment has a parseable
`## Clarifying questions` section, and kept by
`IssueEnhancements::StopForManualReview` on every stop path
(`ISSUE-ENHANCEMENT-011`) — `manual_review_entries` carries them on the
entry's `questions` the same local-only way `clarifying_question_entries`
does (`Array(issue.needs_input_questions)`, no GitHub round-trip during queue
listing). The detail pane then renders the same answer form
`clarifying_questions` entries use (shared partial, sans the agent-context
sidebar, which is scoped to the `clarifying_questions` kind), plus the "Start
enhancement run" action, so answering the questions the agent asked on its
final round is itself an operator-triggered manual review. Both affordances are
available only when enhancement provenance selects that recovery; questions
retained from an earlier enhancement round must not clear a newer dependency,
scanner, reopen-review, or unknown hold. Submitting posts
the standard answer-marker comment and calls
`ClarifyingQuestions::ClearNeedsInput`, which now also treats
`paid_state == "manual_review"` as a clearable source state: it resets
`enhance_issue_rounds` to 0 (the same human-signal reset a `needs_input`
answer already gets) and moves the issue out of the lane — to `new`, or,
when a `create_feature` run is paused on the issue (RDR-053), by resuming
that run under the same `in_progress` queue-time flip an operator-triggered
run gets, so the resume path cannot leave the issue lingering in a lane
auto-pick skips. An issue whose local lookup finds no questions (nothing
stored, nothing parseable in the body) falls back to the state + "Start
enhancement run" button only, as before.
GitHub in-thread answers are not auto-detected for `manual_review` —
`FetchIssuesActivity`'s needs-input recovery paths gate on
`paid_state: needs_input` only — so the inbox answer form is the only
recovery surface for a parked terminal round's questions.

The item returns only when the resumed work itself needs another human
decision, through the existing re-entry producers: an unparseable
enhancement (`IssueEnhancements::StopForManualReview`), the configured round
limit again (`EnhanceIssueActivity#paid_state_for`), or clarifying questions
(the `needs_input` lane). A `sufficient_context: true` verdict correctly
does not return it (`completed` + `create_pr` follow-up). If the queued run
fails, generic failure handling applies (`paid_state: "failed"`, auto-pick
eligible, so generic re-evaluation — not a silent stranding); if it is
cancelled before starting, the issue stays `in_progress` exactly like any
other cancelled run, with `StaleRunDetectorJob`'s orphaned-in_progress
recovery as the backstop. The same queue-time flip covers a `manual_review`
issue queued through the bulk enhance form, which is equally
operator-triggered.

Scoping follows `INBOX-FOUNDATION-006` like every other kind (account+owner
visibility, independent of auto-pick eligibility), not the dashboard's
broader account-wide scope — the same divergence-recording rationale as
`escalated_pr` (`OPERATOR-INBOX-002C`).

Manual review is a state shared by several producers, so recovery is classified
from durable evidence, not by interpreting its displayed reason. The dedicated
reopen-review reason selects a revision-bound, authorized intent-validation
decision: the Inbox shows the current revision, records actor, reason,
decision and revision in account history, and returns the issue to normal
admission without creating an enhancement run. Current local, deployment, or
external dependency records select a dependency wait with a link to its owner
or reference; acknowledgement cannot clear that hold. Current scanner
remediation-attempt state selects scanner evidence and its existing
verification recovery. Current enhancement questions or a legacy exact
enhancement stop message select the existing answer form and enhancement retry;
a historical enhancement run alone is not provenance for the current hold. An
unprovenanced hold remains visibly unknown and offers no speculative action.
Each recovery checks unfinished work before clearing a hold so it cannot overlap
queued or running work.

`Dashboard::EligibilityBreakdown` names `manual_review` as its own bucket
(previously it fell into the unnamed `other_excluded` remainder), so the
account-wide breakdown panel and the scoped inbox lane agree on what the
state means, even though their scopes differ.

### `test_review_pending`

Backed by the `paid-tests-ready-for-review` label itself, via jsonb
containment on `labels` — the same containment convention
`Inbox::Count#merge_approval_candidate_conditions` already uses for
`paid-hold-review`. The gate *is* the label: per
[`tdd-test-review-prs`](../tdd-test-review-prs/tdd-test-review-prs-design.md),
the label "marks the PR as waiting at the red-phase gate regardless of whether
the project uses strict or non-strict TDD," and strict-TDD projects
deliberately wait for a human verdict
(`ScanPaidPrsActivity#scan_tdd_draft_pr` returns nil while the label waits).
Before this kind existed, that wait had no operator surface anywhere — the
`merge_approval` lane requires `pr_review_phase: "ready"` and a TDD
test-review PR is `draft`, so a PR parked solely on the human verdict was
invisible in the Inbox (#4212).

The query filters open pull requests in `draft`/`restarted` phases whose
labels contain `paid-tests-ready-for-review`, independent of `paid_state`
(the gate is the label, not the state — the same state-agnostic shape
`retry_limited` uses), scoped through the standard account+owner Inbox
visibility (`INBOX-FOUNDATION-006`) — deliberately *not* gated on
`auto_pick_enabled`: a project parked with automatic picking off can still
have a draft PR waiting on a human test-review verdict, and the operator
needs to see that regardless of the project's automation setting (#4221).
Because the lane is label-derived, it clears naturally the moment a verdict label
replaces the ready-for-review label (`sync_tdd_test_review_verdict!` /
`Tdd::ReturnToTestReview`), without waiting for the follow-up
phase transition — the answer to the "verdict label vs draft exit" question
is the label, since that is what the gate reads.

`waiting_since` approximates the wait with `github_updated_at`: GitHub bumps
a PR's `updated_at` when the label lands, so the value post-dates the true
gate start at worst by being newer; resolving the exact label timestamp
(`latest_label_applied_at`) costs a per-entry issue-events API call, which
queue listing must not make (the same no-API-call principle
`OPERATOR-INBOX-002D` records for `question_summary_for`). The entry's action
link goes to the pull request — the review surface itself, since there is no
implementation diff yet.

This is the first label-derived lane, so cache invalidation needs a new
condition: `saved_change_to_labels?` on pull requests joins
`Issue#inbox_count_cache_invalidation_needed?` (phase and github_state
transitions already bump via `merge_approval_candidate_state_changed?`).
A label-only write is cheap to bump on — the cache version is an integer
bump, and PR label writes are rare relative to issue traffic.

## Shared planning-decision context

`feature_decision` remains one feature-scoped Inbox entry even when its open
decision holds several linked implementation tasks. `Inbox::FeatureDecisionContext`
projects the already-authoritative `FeatureDecisionReadiness` result alongside
the persisted open decision, linked task identities, and current design-PR
heads. The web pane and API consume that same projection, so an operator can
see the exact claim, current revision, affected work, and policy-specific next
action without treating a planning label, a chat reply, or an evidence note as
design acceptance. The projection performs no assessment or write: inline
answers continue through `FeatureIntents::RespondToDecision`, and contextual
chat continues to use the canonical record context. This preserves a
confidence-driven feature's automatic release path while never manufacturing a
whole-feature approval boundary.

## Navigation

The inbox is a top-level nav item (desktop and mobile), placed immediately
after Dashboard and before Projects, with an unread-style count badge — the
same first-class placement as the notifications bell.

A full `Inbox::Queue.call` per page render is too heavy for the nav: it loads
issue bodies to parse clarifying questions, resolves the operator's visible
projects, and queries open plan reviews. So the badge is async, not inline:

1. The nav renders a lazy Turbo Frame (`inbox_nav_badge_desktop` /
   `inbox_nav_badge_mobile`) pointing at `GET /inbox/count` — the same lazy-frame
   pattern the notification bell's dropdown content already uses. Page render
   never builds the queue.
2. `Inbox::Count` uses the actionable availability projection, including
   the same question-presence check as the list. The projection caches
   counts per user for 90 seconds via `Dashboard::CacheVersion` (scope
   `:inbox`), the same account-scoped version-bump pattern
   `Dashboard::QueuePreview` uses.
3. The version bumps on queue-mutating events: `Issue` bumps it whenever
   `needs_input_since` changes or a waiting issue flips `github_state`
   between open/closed (covers entering needs_input, answer submission,
   manual-review escalation, and direct GitHub close/reopen without waiting
   for TTL expiry); `Orchestration::DecompositionDecisions::Log` bumps it on
   every decision write (covers both a new pending plan review appearing and
   an existing one resolving, since `open_plan_reviews` reads the latest
   decision per workflow).
4. A cycle spanning multiple projects counts once in the badge and once
   per participating project in the filter. Changes to effective edges
   and node eligibility invalidate the shared matrix after commit.
   The Inbox shows the exact
   rendered total. Both badge links open the unfiltered actionable list.
   A compact indicator above 99 keeps the exact count in its accessible
   label. The appearance setting hides both navigation badges without
   mutating requests or marking notifications read.

Future inbox kinds extend the count the same way `Inbox::Queue` extends: add
the candidate query to `Inbox::Availability` and a matching cache-bump site, no nav
or controller changes needed. `action_required` uses notification lifecycle
updates as its cache-bump source. `escalated_pr` needed no new cache-bump
site: `Issue#merge_approval_candidate_state_changed?` already watches
`saved_change_to_pr_review_phase?` for every pull request (despite its name,
it is not merge-approval-specific), so a transition into or out of
`escalated` already bumps `Dashboard::CacheVersion::INBOX_SCOPE` today.
`manual_review` follows the `sync_needs_input_since` precedent instead: a
`sync_manual_review_started_at` callback stamps/clears
`manual_review_started_at` on `paid_state` transitions, and
`saved_change_to_manual_review_started_at?` joins the cache-invalidation
predicate the same way `saved_change_to_needs_input_since?` already does.

## Decisions

- **Ransack adapter at the typed queue boundary:** Inbox entries are a
  projection of different authorized records, phase-relevance calculations,
  personal removals, and synthetic dependency cycles, not a common Active
  Record relation. `Inbox::Search` therefore accepts only `q[text_cont]` and
  uses Ransack against the queue's already-authorized Project (`owner`, `repo`)
  and Issue (`title`, `body`) records before intersecting their IDs with queue
  entries. The adapter also compares that allowlisted term with the displayed
  title and summary on each authorized entry. This narrow projection keeps
  synthetic and non-Issue-backed lanes searchable without pretending the
  heterogeneous queue can be represented by one Active Record relation.

- **One queue service, not per-page queries**: the inbox page and any future
  queue consumers should share one typed discovery path.
- **Authorized visibility is independent of auto-pick eligibility (#4221)**:
  every inbox kind that used to filter projects through `auto_pick_enabled` +
  `Issues::AutoPickProjectGate` (`INBOX-FOUNDATION-006`) now filters only on
  account isolation and owner visibility. A project with automatic picking
  disabled can still have human-review work waiting — a draft PR parked at
  the TDD test-review gate, an escalated PR, a `manual_review` issue — and an
  operator must be able to see and resolve it. Automatic work-selection
  eligibility (`Issues::AutoPickProjectGate`, `auto_pick_enabled`) remains the
  correct gate for `Dashboard::EligibilityBreakdown` and the auto-pick
  scheduler itself; it is simply not a visibility filter for human-action
  Inbox entries.
- **Legacy routes remain as aliases**: `/dashboard/needs_input` and
  `/plan_reviews` redirect to the inbox instead of rendering parallel surfaces.
- **Selection is route-based**: `/inbox` renders the first actionable entry
  and `/inbox/:entry_id` renders that member route as the explicit detail
  state, with stale member paths redirecting to `/inbox` instead of silently
  selecting a different record.
- **Missing waiting timestamps remain visible**: legacy entries with a nullable
  waiting timestamp stay actionable and render `Waiting —` instead of deriving
  an inaccurate age or failing the inbox page.
- **`retry_limited` shares the cache-invalidation pattern with
  `manual_review`**: the abandonment timestamp flips on
  `abandon_due_to_runner_retry_cap!` /
  `abandon_due_to_push_permission_rejection!` and on
  `clear_runner_retry_abandonment!`, so
  `saved_change_to_runner_retry_abandoned_at?` joins
  `Issue#inbox_count_cache_invalidation_needed?` the same way
  `saved_change_to_manual_review_started_at?` already does
  (`OPERATOR-INBOX-002D`). No bespoke callback needed — the abandonment and
  clearing producers write the timestamp, the existing
  `after_commit :bump_inbox_cache_version` callback picks up the change.
- **Temporal signaling remains controller-driven**: the inbox changes the UI
  surface, not the workflow contract. `approve_plan`, `reject_plan`, and
  `revise_plan` remain the bridge into `Workflows::PlanningWorkflow`.

## Decision briefs

Every actionable Inbox entry has one deterministic `Inbox::DecisionBrief`
projection. It is built from the current queue entry and its persisted
assessment/evidence, never from a rendered summary or an LLM call. The HTML
list uses only the decision and change fields needed for its concise summary;
selected detail, API and MCP entries, and contextual chat use the full
projection. Queue construction does not preload prerequisite dependencies
solely for decision briefs. API and MCP lists batch that association after
pagination for entries whose first prerequisite needs a local title; a
selected partial-closeout detail resolves its own recommendation.

The brief names the agreed intent when an authoritative feature approval is
linked to the work item, together with its source, current approved revision,
and separate repository context. An unapproved feature record is disclosed as
not yet agreed intent; an entry with no linked approved intent says so rather
than promoting its queue title to a project goal. An issue may intentionally
serve several designs, so when more than one current approved feature intent is
linked, the brief preserves every linked intent (each with its own source and
approved revision) and discloses that several exist, rather than treating the
most recently approved design as the authoritative goal — approval time does
not supersede a different design. What changed, the exact decision or action,
the supported recommendation and its reason, the waiting work, and the next
state after the primary action. A recommendation is present only where the
structured source supports it. Otherwise the brief explicitly names the
unknown and asks one focused question. Detailed evidence, examples, and
history remain in the lane-specific detail and collapsed disclosures.
The HTML brief keeps approved revision identifiers in a collapsed native
"Approved intent details" disclosure. Agreed goals and their sources remain
visible, including every concurrent approved intent. API and chat projections
retain the complete revision data.
The brief labels its next action as prose; filled primary styling belongs to
the interactive action control in the sticky action area.

- `spec/services/inbox/decision_brief_spec.rb` covers the deterministic
  contract across every queue lane, including evidence fallbacks, concise
  product questions, human-readable partial-closeout prerequisites,
  approved-intent source/revision disclosure, and preservation of every linked
  approved intent in the single- and multi-design cases.

## Testing

- `spec/services/inbox/queue_spec.rb` covers typed discovery of
  clarifying-question, plan-review, merge-approval, and action-required
  entries.
- `spec/requests/dashboard_spec.rb` covers legacy dashboard redirects into the
  inbox.
- `spec/requests/inbox_spec.rb` covers the inbox layouts, member selection,
  stale-entry redirects, and action-required detail rendering.
- `spec/system/inbox_chat_popup_spec.rb` drives a real browser and asserts
  the desktop split-pane's actual geometry (queue and detail side by side,
  not stacked as two rows) in addition to its existing pane-visibility and
  mobile-collapse coverage — `spec/system/dashboard_inbox_spec.rb`'s
  `:rack_test` driver never applies CSS, so it cannot catch a broken grid
  declaration (#3876).
- `spec/requests/plan_reviews_spec.rb` covers signal dispatch and inbox
  redirects after review actions.
- `spec/requests/projects/clarifying_questions_spec.rb` covers inbox queue
  return/next-navigation through the existing answer form.
- `spec/requests/navigation_spec.rb` covers top-level nav placement, Insights
  dropdown removal, and the lazy badge frame markup.
- `spec/requests/inbox_spec.rb` also covers `GET /inbox/count` badge
  rendering (zero/hidden, count, compact indicator above 99).
- `spec/services/inbox/count_spec.rb` covers the actionable count and
  cache invalidation on needs_input transitions and decision writes.
- `spec/services/inbox/queue_spec.rb` and `spec/services/inbox/count_spec.rb`
  cover `escalated_pr` discovery, scoping, and cache invalidation on
  `pr_review_phase` transitions into and out of `escalated`.
- `spec/requests/inbox_spec.rb` covers `escalated_pr` detail rendering
  (agent-failure reasons vs. `awaiting_approval`) and the inbox-scoped
  `return_to` on the Unblock action.
- `spec/requests/agent_runs_spec.rb` covers `unblock_escalation`'s
  inbox-aware redirect.
- `spec/services/inbox/queue_spec.rb` and `spec/services/inbox/count_spec.rb`
  cover `manual_review` discovery, scoping, and cache invalidation on
  `paid_state` transitions into and out of `manual_review`.
- `spec/services/inbox/queue_spec.rb` and `spec/services/inbox/count_spec.rb`
  cover `retry_limited` discovery (including the
  `push_permission_abandoned?` Push Blocked vs Retry Cap distinction), the
  same account+owner visibility the other inbox kinds use, and cache
  invalidation on `runner_retry_abandoned_at` transitions into and out of
  the lane via `clear_runner_retry_abandonment!` and the
  runner-retry-cap / push-permission abandonment producers.
- `spec/requests/inbox_spec.rb` covers `manual_review` detail rendering (reason,
  age, and the `resume_manual_review` action).
- `spec/requests/agent_runs_spec.rb` covers `resume_manual_review` queuing a
  manual `enhance_issue` run, its inbox-aware redirect, the queue-time
  `manual_review` → `in_progress` transition (state/lanes/badge on success,
  state preserved on budget/no-runner failure, graceful stale re-click), and
  the same flip through the bulk enhance form.
- `spec/services/dashboard/eligibility_breakdown_spec.rb` covers the named
  `manual_review` bucket.
