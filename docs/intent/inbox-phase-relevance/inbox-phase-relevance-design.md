---
parent: PAID
prefix: INBOX-PHASE-RELEVANCE
---

# Low-Level Design: Inbox Phase Ownership and Relevance

Implements the Inbox half of
[RDR-077](../../rdrs/RDR-077-automation-phases-and-work-item-authorization.md).

## Phase ownership

Ownership is assigned when the request is produced and persisted in
`inbox_request_ownerships`, keyed by the stable request key
`"<kind>:<record_id>"`. Producers that own issue state call
`Inbox::PhaseOwnership.record!` as they write the request (for example the
enhancement stop paths that write `needs_input` / `manual_review`).

`Inbox::PhaseOwnership.classify(entry)` covers legacy and derived requests from
existing evidence — record kind, `manual_review_reason`, the latest run goal,
`pr_review_phase`, and notification metadata:

| Kind | Phase |
| --- | --- |
| `clarifying_questions`, `plan_review` | issue preparation |
| `merge_approval` | merge |
| `escalated_pr`, `manual_review` (CI/conflict/dependency reasons), `retry_limited`, `intent_conformance`, `change_intent_draft`, `partial_closeout`, `test_review_pending`, `traceability_gap` | coding |
| `manual_review` (enhancement rounds) | issue preparation |
| `action_required` | operations |
| `feature_decision`, `project_setup_pending` | discovery |
| `traceability_gap` (unverifiable coverage) | platform (no phase) — an access problem a disabled coding phase must not hide |

A request whose evidence does not resolve to a phase is recorded with
`responsible_phase = NULL` and `classification_state = "unknown"`. Unknown
ownership stays visible in the default Inbox with an explicit classification
gap: ambiguity must never silently hide work or imply execution authority.
Project-independent platform, credential, and safety requests are recorded as
platform requests (no phase) and follow the same visibility rule.

Agent-run admission and source-closure recovery notifications are manual
recovery requests for existing work. Their visibility does not depend on
Operations automation. Execution still requires the applicable permission,
phase and budget checks at the action boundary.

## Request identity and occurrences

`Inbox::RequestIdentity` derives:

- `request_key` — `"<kind>:<record_id>"`, stable across rebuilds.
- `occurrence` — the producer-owned timestamp the request has been waiting
  since (`needs_input_since`, `manual_review_started_at`, `blocked_since`,
  `waiting_since`, `created_at`, …), or a deterministic producer-state token
  for derived requests such as project setup. Polling, re-reading, routine
  readiness evaluation, and unchanged saves never change it; a fresh manual
  occurrence or materially changed producer state does.

## Relevance

`Inbox::PhaseRelevance` returns, per entry, one of:

- `:actionable` — phase enabled, or an active grant covers the phase and work,
  or the request completes an outstanding explicitly started manual action
  (`Automation::ContinuationGrantLookup` also answers "is this work under an
  outstanding manual action"), or the request is platform/unknown.
- `:disabled_phase` — phase-owned and none of the above; hidden from the
  default list, visible in the **Disabled phases** view with its stop reason and
  recovery action.

Hiding never resolves, clears, comments, or changes readiness.

`Inbox::Queue` accepts `scope:` (`actionable` default, `disabled_phases`,
`removed`). When phase relevance governs visible projects, `Inbox::Count`
reuses `Inbox::Availability`'s versioned per-user matrix so lists, counts,
badges, and indicators share grants, manual-action state, and record-specific
ownership without independently rebuilding every queue lane when the matrix is
already warm. With rollout disabled, the shared projection uses per-lane
queries and applies the same personal suppression as the actionable list.
An active personal removal requires entry construction only for the affected
lanes, leaving unrelated lanes on their lightweight count paths.

## Personal removal

`inbox_removals` stores one durable `(user, request_key, occurrence, phase,
entry_kind, project_id, removed_at, cleared_at)` record. A request is suppressed
for that user while a removal row exists whose occurrence is not older than the
request's current occurrence. When the uniqueness constraint is first enforced,
legacy duplicates collapse to the row with the latest persisted state change so
an older suppression cannot override a newer return event. Removal writes
re-check this boundary under the row lock before assigning attributes, so a
replayed, delayed, or racing removal call carrying an occurrence an active row
already suppresses is a no-op and the newest persisted occurrence always wins.
Restore events also compare the observed occurrence and removal timestamp under
the row lock. A delayed restore cannot clear a newer personal removal, including
one made for the same request occurrence, or record a second return event.
The concurrent unique-index build retries this deduplication and rebuild cycle a
bounded number of times, reporting every retry and the terminal failure before
leaving the migration unapplied for operator recovery.
Removal writes also retry a concurrent insert only a bounded number of times;
after exhaustion they surface the database failure instead of looping.
Removal is presentation-only: the underlying work,
questions, comments, and authorization are untouched, other users are
unaffected, and the item stays inspectable via the **Removed** filter, direct
link, and related-item history.

Return events:

- **Phase enablement** — `Automation::PhaseSettings::Update` returns the phases
  that transitioned disabled → enabled. Saving an already-enabled phase is not
  a transition. `Inbox::Removals::RestoreOnPhaseEnablement` clears suppressions
  for phase-owned requests in those phases that are still actionable.
- **Fresh manual work** — a new occurrence makes the stored removal older than
  the request, so eligibility returns automatically, including when the
  questions are unchanged. Delayed events carrying an older occurrence cannot
  resurrect an item removed after it.

Classifying a legacy request never clears a removal.

## Rollout

Phase relevance is behind `FeatureFlags.enabled?(:automation_phases, project:)`;
while the flag is off, phase-owned requests remain in the default list.
Personal removal is an independent per-user presentation control and applies
to the default and Removed views regardless of that rollout flag.
