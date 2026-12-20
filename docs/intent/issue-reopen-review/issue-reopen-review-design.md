---
parent: PAID
prefix: ISSUE-REOPEN-REVIEW
---

# Low-Level Design: Issue Reopen Review

## Purpose

A GitHub issue can be reopened by a chat tool or any other external actor after
Paid has completed or recommended closing it. That transition invalidates the
previous completion decision: the current intent and the original resolution
must be validated before Paid can treat the issue as complete again.

## Reopen gate

`Issues::UpsertFromGithub` is the single synchronization boundary for GitHub
issue state. By default, when it observes a persisted non-PR issue transition
from `closed` to `open`, it places the issue in `manual_review` with the dedicated reopen
review reason. The Inbox exposes this state to an operator, and ordinary
automatic selection remains state-neutral; completion remains gated until the
review is resolved.

An operator resumes the issue from manual review only after validating whether
the original intent remains valid and whether new work is required. The
authorized decision is bound to the GitHub revision displayed in the Inbox and
records its reason in the account audit trail; a changed revision requires a
fresh decision. This clears only the reopen-review hold and returns the issue
to normal admission — it does not create a generic enhancement retry.
The dashboard, bearer Inbox API, and confirmed MCP/chat tool expose the same
resolution operation and authorization, so an operator can record that decision
without changing surfaces.
Automated completion activities re-check this gate immediately before changing
an issue to `completed`, so an in-flight run cannot overwrite it after sync.

## Chat-tool policy

The chat `edit_issue` tool directs callers to `create_issue` for new work
related to a closed issue. Reopening is an exception: the tool consults GitHub's
current state before it permits an open transition, so a stale or missing local
mirror cannot bypass the guard. A caller authorized to manage issues must
provide the normal write confirmation, an explicit
`reopen_review_confirmed` acknowledgement, and a non-blank `reopen_reason`.
The tool records the authenticated Paid user, timestamp, and reason on the
issue and in the account audit trail, then explicitly places it in reopen
review even when the pre-update local state was stale. While the synchronized
reopen review is pending, the tool refuses a close transition. These checks
make an agent's confirmation intentional and prevent it from immediately
undoing the gate it triggered.

## Observation-only repair recurrence

An authenticated intent decision for a managed PgHero repair can survive an
observation-only scanner close/reopen cycle. This preserves permission to
investigate the same repair, never its previous completion or acceptance.
Changed repair scope and externally initiated reopenings require normal review.

The explicit decision records a structural scope digest in the existing account
audit trail. Its inputs bind the trusted issue, authored text, repair identity,
instructions, rationale, covered finding identities and acceptance requirement.
Observation samples, recovery status and acceptance fulfillment are excluded;
fulfillment retains the original acceptance requirement and source.

The scanner records the exact successful GitHub reopen response, body digest
and revision against that decision before saving its local checkpoint. It omits
the redundant reopening comment when recording this evidence, so that comment
cannot immediately invalidate the response revision. The producer consumes
the evidence immediately when the local issue is already eligible and has no
unfinished run; otherwise subsequent synchronization consumes it. Consumption
happens once under the issue lock and records the retained decision.
It clears only the dedicated reopen-review hold and creates no agent run or
continuation allowance. Active work, unknown provenance, stale response data,
changed scope, legacy decisions without a scope digest and other manual holds
remain gated. A later sync can reconcile a webhook that arrived before the
scanner recorded its successful response.
