# Test impact shadow rollout decision, 2026-12-02

## Proposed decision

Promote automatic **shadow collection** after this decision's normal review and
current-main verification. Keep selective PR execution disabled. Full PR tests
and the full-suite coverage gate remain authoritative. This report changes no
repository variable, policy flag, recovery setting or operating worker.

This supersedes the earlier collection hold once reviewed; it does not supersede
issue #5474's recovery, source-audit, actual selected-CI cost and rollback requirements.
The [earlier decision](tia-shadow-rollout-decision-2026-11-30.md) and
[regression campaigns](tia-regression-campaigns-2026-12-01.md) retain their exact
revisions and limitations.

## Trusted baseline

Full main CI [46800721678, attempt 2](https://github.com/viamin/paid/actions/runs/46800721678)
and system tests [46800721559](https://github.com/viamin/paid/actions/runs/46800721559)
passed at `c9b3479e966b7c7f999a60021e63283a3f964f9a`.
Publisher [46811169037](https://github.com/viamin/paid/actions/runs/46811169037)
verified both required workflows and published artifact `15570787235`.
Independent download verification matched all five manifest digests. The shard
inventories are disjoint and cover all **2,448 spec files**, partitioned as
488/490/490/490/490. The source, recipe, producer attempt and raw map hashes are
retained in [the measurement receipt](tia-main-baseline-cost-2026-12-02.json).

This is an exact `c9b3479e` baseline. Later main revisions require their own full
verification and normal publication checks; this report does not relabel the
baseline as a newer revision.

## Executed costs

| Observation | Uncollected full run | Collected full run |
| --- | ---: | ---: |
| CI runner work | 6,531s | 6,475s |
| CI active elapsed time | 2,518s | 2,497s |
| Summed shard test steps | 4,126s | 3,997s |
| Map export steps | no collection | 20s |

The collected baseline publisher consumed **40 runner seconds**, including
checkout and setup; verification/publication preparation measured 7.53s. Both
observations reuse the same successful system verification (189 runner seconds).
The resulting accounted totals are 6,720s for the uncollected CI plus system
observation and 6,704s for collected CI, that system verification and publisher.
Export is already included in collected CI and is not added twice.

These control-first observations have different cache, runner and contention
conditions. The lower collected time is **not evidence of a collector speedup**.
The original control's reporter/coverage artifacts were not archived before the
complete rerun and became unavailable. Per-example and covered-line equivalence
for these two attempts is therefore **unverified**. Earlier independently
validated paired reporter/coverage measurements remain separate evidence; this
report does not transfer their equivalence claim to `c9b3479e`.

## Why shadow collection is justified

The earlier paired runs verified real Paid RSpec, SimpleCov, TestProf and
FactoryBot behavior without changing fixture semantics. The later regression
campaigns retained bounded dependency-fault detection and conservative full
fallback. The new full-main collection supplies complete, green, reporter-bound
maps, with measured export and publication costs. These observations support
continued full verification with automatic map refresh; they do not justify
skipping PR tests by themselves.

Historical selection still fell back on 10 of 11 representative changes.
Executed RSpec subset ratios in the bounded campaigns are not ordinary whole-CI
savings. Selective promotion still needs a reviewed benefit decision using an
actual eligible selected PR, enabled and rehearsed recovery on an honest pinned
executor, final source/recipe audit binding, stable receipt checks and an actual
kill-switch full-fallback exercise.

## Activation and rollback

After normal review, retain a verified current-main baseline and enable only
`PAID_TIA_SHADOW_ENABLED=true`. Clear the exact owned bootstrap SHA after its
baseline is retained. Leave `PAID_TIA_SELECTIVE_ENABLED` unset and
`source_inspection_audit_complete=false` until their separate gates pass.

To stop collection and prediction, set `PAID_TIA_DISABLED=true`. Normal full PR
and main verification remain required. Disabling shadow alone also stops future
automatic collection without converting a selected result into full evidence.
