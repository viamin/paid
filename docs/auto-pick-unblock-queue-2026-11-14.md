# Paid PR closeout and auto-pick unblock queue

Snapshot: 2026-12-06 18:43 UTC. Refresh GitHub and Paid state before acting; this checklist
is a navigation aid, not merge authorization or current runtime evidence.

## Priority

Close PRs that improve Paid's ability to complete other PRs: CI speed,
reliability, queue progress, and changes mirrored in the local checkout.
Preserve active source owners and finish existing PRs before opening replacements.

## Local workspace mirrors

Tracking: [#6154](https://github.com/viamin/paid/issues/6154).

| PR | Remaining contribution | Verified state at this snapshot |
| --- | --- | --- |
| [#5838](https://github.com/viamin/paid/pull/5838) | Preserve retained output before manual retry | Merged as `a933ea9d`; current full CI passed 32,909 examples with zero failures; #5386 closed |
| [#5943](https://github.com/viamin/paid/pull/5943) | Boot-scoped worker slot pools | Merged as `09e70d84`; current full CI passed 32,905 examples with zero failures; #5942 closed |
| [#5898](https://github.com/viamin/paid/pull/5898) | Bound stalled-closeout evidence queries | Merged as `ec1b6e06`; current full CI passed 32,919 examples with zero failures, including all 319 focused examples |
| [#5894](https://github.com/viamin/paid/pull/5894) | Omit audit history from ordinary Project reads | Merged as `ea77cfeb`; current full CI passed 32,909 examples with zero failures, including all 453 focused examples; #6160 closed |

At this snapshot the manually updated checkout is at `0564507a`, with nine
remaining modified paths belonging to [#6162](https://github.com/viamin/paid/pull/6162).
They match the scope-feature files at published `33e7531f`, which retained
the prior `5b316524` implementation while importing accepted main. The prior
full CI passed 33,037 examples with zero failures and five existing pending
examples. Review found a provider-error retry-classification bug; its correction
passed 159 examples and is being composed with the retained imports. There are no
unbound modified paths in the verified inventory. Do not remove retained work
or claim the checkout is clean.

[#6164](https://github.com/viamin/paid/pull/6164) merged as `0564507a` after 94
focused examples and full CI passed. #6092 remains open for its original
operating acceptance. [#6172](https://github.com/viamin/paid/pull/6172) merged as
`2749c5b3`; its source delivery does not establish operating scheduler adoption.
[#5892](https://github.com/viamin/paid/pull/5892) merged as `aa521d34` after
814 model/migration examples, full CI and a clean independent review passed.
Issue #5891 remains open for operating migration, latency and collector acceptance.

Keep preimages and reconcile the manually controlled checkout without removing
foreign work. Do not claim auto-update is unblocked until its supported
dirty-tree check passes. The user controls manual checkout updates; source
merge and operating worker adoption remain distinct acceptance steps.

The original operational history is preserved locally, outside tracked source, at
`.git/pr-progress-workspace-reconciliation-6154/operational-history-ec8c411ba8bf32a28456a302084f6b1de2c4bd2bcc694bf91ff454a039505059.md`.
Its SHA-256 is `ec8c411ba8bf32a28456a302084f6b1de2c4bd2bcc694bf91ff454a039505059`.
Historical implementation evidence also remains in the owning issues and PRs.

## Other verified stops

- [#5948](https://github.com/viamin/paid/pull/5948): its artifact-only conflict-scope
  reassessment finished with a timeout. Preserve the real scope gate; an unchanged
  retry is not new capability evidence.
- [#5918](https://github.com/viamin/paid/pull/5918): merged as `cf161cc5`,
  retaining the manifest/encoding/entrypoint validation checks alongside
  accepted recovery behavior. Its earlier unique-contribution stop is resolved.
- [#6142](https://github.com/viamin/paid/pull/6142): TIA fallback improvements have
  two dependency-input differences from registered Image6 (`Gemfile` and
  `Gemfile.lock` at head `d4ea9341`). Follow its owner's current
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
