# Paid PR closeout and auto-pick unblock queue

Snapshot: 2026-12-06 08:17 UTC. Refresh GitHub and Paid state before acting; this checklist
is a navigation aid, not merge authorization or current runtime evidence.

## Priority

Close PRs that improve Paid's ability to complete other PRs: CI speed,
reliability, queue progress, and changes mirrored in the local checkout.
Preserve active source owners and finish existing PRs before opening replacements.

## Local workspace mirrors

Tracking: [#6154](https://github.com/viamin/paid/issues/6154).

| PR | Remaining contribution | Verified state at this snapshot |
| --- | --- | --- |
| [#5838](https://github.com/viamin/paid/pull/5838) | Preserve retained output before manual retry | Current full CI passed 32,909 examples, zero failures and five existing pending examples; clean current-head review posted; review run still finishing |
| [#5943](https://github.com/viamin/paid/pull/5943) | Boot-scoped worker slot pools | Merged as `09e70d84`; full CI passed 32,905 examples with zero failures; #5942 closed |
| [#5898](https://github.com/viamin/paid/pull/5898) | Bound stalled-closeout evidence queries | Full CI passed 32,897 examples with zero failures; Paid coding follow-up active and preserved |
| [#5894](https://github.com/viamin/paid/pull/5894) | Omit audit history from ordinary Project reads | Refreshed and Ready; complete Project/history scope passed 453 examples with zero failures; current full CI and review queued |

All remaining local source and intent changes map to these PRs. This checklist
also needs repository delivery. Keep local changes until their exact contributions
are accepted, then reconcile against accepted main without removing foreign work.
Do not claim auto-update is unblocked until its supported dirty-tree check passes.
The user controls manual checkout updates; merging a PR does not authorize an
operating worker restart or adoption.

## Other verified stops

- [#5948](https://github.com/viamin/paid/pull/5948): its artifact-only conflict-scope
  reassessment finished with a timeout. Preserve the real scope gate; an unchanged
  retry is not new capability evidence.
- [#5918](https://github.com/viamin/paid/pull/5918): recovery functionality overlaps
  accepted #6022, but validation checks and UTF-8/C-locale boot regressions remain
  unaccounted for. Do not close it as fully superseded or copy its stale API over
  the accepted implementation.
- [#6142](https://github.com/viamin/paid/pull/6142): TIA fallback improvements have
  different dependency inputs from registered Image6. Follow its owner's current
  matching-image and review work; the common explicit-image reuse proof does not
  cover this PR.

## Acceptance boundaries to retain

- [#5473](https://github.com/viamin/paid/issues/5473): operating main-CI recovery
  acceptance remains separate from incorporated source and historical tests.
- [#6074](https://github.com/viamin/paid/issues/6074): accepted executor handoff
  requires its actual compatibility, drain, launch and rollback evidence.
- [#6052](https://github.com/viamin/paid/pull/6052): preserve its owner's internal
  TIA technical blocker. The authorized CI-only trial did not waive selected-proof
  automatic-merge safeguards or broader acceptance.

## Closeout procedure

1. Refresh expected head, accepted main, source actors, checks, review feedback,
   explicit dependencies and human decisions.
2. Resolve substantive findings on the existing PR; keep passing evidence bound
   to the tested source and disclose pending or unrun acceptance.
3. Run Paid's normal merge, execution-scope and intent checks. Never clear a real
   stop merely because a narrower test or review passed.
4. Merge only the verified expected head, or close a superseded PR after every
   unique contribution is accounted for. Let implementation PRs close their
   tracking issues; retain broader operating acceptance issues until proven.
5. Re-audit local changes after accepted updates. Preserve preimages and foreign
   hunks; distinguish source delivery from runtime adoption and workspace cleanup.
