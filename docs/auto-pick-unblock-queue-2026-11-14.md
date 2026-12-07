# Paid PR closeout and auto-pick unblock queue

Snapshot: 2026-12-07 14:43 UTC. Refresh GitHub and Paid state before acting; this checklist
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

The last verified checkout inventory (13:53 UTC) is at `ea1de55d`, with 60
modified or untracked paths. Preserve all of them:

| Scope | Verified workspace binding | Remaining closeout |
| --- | --- | --- |
| [#6207](https://github.com/viamin/paid/pull/6207) | 29 feature paths match qualified `73ab7f2`; current `027eb409` changes only the dependency pin | Merged as `2aafbc20` after full CI passed 33,270 examples and all normal gates; #6206 closed, #6122 operating acceptance remains open |
| [#6208](https://github.com/viamin/paid/pull/6208) | Initial guard app/spec match `384da8e`; two intent files contain only its owning additions | Initial full CI passed 33,262 examples; the corrected guard passed 965 examples across seven whole files and is awaiting combined full CI |
| [#6166](https://github.com/viamin/paid/pull/6166) | Nine feature paths match `c5eb187` exactly | Five whole files passed 110 examples, including all eleven prior failures; current `18a5576` passed security and full CI (33,270 examples); independent review remains pending |
| Accepted source | Ten paths match accepted `d5bb1489` | #6165 merged; #6103 remains open for fresh operating evidence |
| Foreign work | Seven retained startup paths associated with #6189, plus the user note `in_progress_sessions.md` | Preserve these preimages; no claim that they equal the latest PR head |

The #6208 follow-up preserves intended dependency edits, reports failed
lockfiles without exposing contents, and uses existing retention for failed
verification work. Its seven-file correction passed 965 examples after
failing-first mutation, reconnect and cancellation checks. Combined full CI and
operating adoption remain separate; the 13:53 workspace inventory predates it.

[#6164](https://github.com/viamin/paid/pull/6164) merged as `0564507a`; #6092
retains its original operating acceptance. [#6172](https://github.com/viamin/paid/pull/6172)
merged as `2749c5b3`; source delivery does not establish scheduler adoption.
[#5892](https://github.com/viamin/paid/pull/5892) merged as `aa521d34`; #5891
retains operating migration, latency and collector acceptance.

[#6203](https://github.com/viamin/paid/pull/6203) automatically merged as
`8f3cb997` on December 7, closing #6202 and #6128 after its normal checks and
review passed. Its qualified websocket-driver 0.9.2 pin is reused by the current
PRs; it was not in the 13:53 workspace inventory. Refresh the dependency-install
and worker-handoff receipts before assuming either has reached the local system.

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
- [#6142](https://github.com/viamin/paid/pull/6142): current `9d6ec4df`
  retains its TIA changes and fork pin while importing the qualified security
  pin. Thirteen whole files passed 158 examples; new full CI is pending. Its
  dependency key still differs from the common review image; no image allowance
  or matching-capability credit was renewed.
- [#6011](https://github.com/viamin/paid/pull/6011): the 14:10 normal gate had
  green checks and clear review/freshness/intent signals, but automatic
  conflict-repair scope evidence remained unresolved. Preserve that gate;
  #6207 source delivery alone does not complete the actual assessment.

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
