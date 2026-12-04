# Local worker snapshot acceptance

Track implementation and operating evidence in #6050, with generation-manager
acceptance retained under #6000. The local devcontainer is the operating
acceptance environment.

The source snapshot must preserve main, staging state and local edits. Initial
conversion must verify a frozen standby, drain the primary Temporal cohort and
retire its exact process instances before admitting the snapshot. Web and
GoodJob must retain their original processes. Later compatible snapshots must
admit new work while the prior generation drains, support rollback before
retirement, and retain recovery state without repeated stop signals.

Private receipts live under `tmp/worker-snapshot-6050-live/`. They record actual
commit identities, worker boots, admission state, source-preservation checks,
health and any missing capability. Snapshot operations must not run setup,
prune databases, cancel owners or alter execution budgets. An uncaptured
upstream revision or incompatible change remains deferred.

## Initial conversion verified

At 2026-12-02T23:10:14.369244+00:00, the operating cohort converted to clean commit
`6edfc6cf48a1bb3acdb97f3e8e6d986053d25551`. Both source identities, shared budgets and service
identities matched. The exact original worker instances exited after SDK
acknowledgement. Primary HEAD, staging and local source were preserved, with
operational-note exclusions declared. No setup or database pruning ran.

The replacement agent/poll PIDs were 1781916 and
1781915. The primary web and job services remained
running, and the maintenance scheduler pauses were restored. Detailed receipts
retain the failed pre-launch attempts and their operator reconciliation.

## Rolling handoff and rollback verified

A second clean generation admitted real agent and poll activities while the prior
workers remained alive. A declared, bounded shared admission-lock fixture held
the prior agent gate for deterministic pre-retirement rollback; it did not
represent an agent CLI task. The fixture was released when rollback began.

Rollback fenced both cohorts until replacement RunAgent33597 finished under its
original execution allowance, then retired the replacement and restored the
prior source identity. Interrupted recovery completed through `--recover`.
This protocol pauses new admission during rollback; forward handoff keeps new
admission open while the old generation drains.

The subsequent forward handoff adopted clean source
`fe973f280249e573d79913153c34e122230c0aa1` in generation
`f7bf3c7dbfb049ad977f1b538a09ff0c`. Source/pool/service checks passed, primary
source and staging matched the capture, and all prior exact worker instances
and the fixture holder were absent. Web health returned 200 and its original
service processes remained alive. No owner was cancelled and no deadline,
concurrency allowance or retry budget was increased. Fresh retired readiness
observations can keep the trusted adoption check unknown for five minutes.

A subsequent forward handoff verified real agent CLI overlap at
2026-12-02T23:54:48Z: old worker1841783 retained RunAgent33580 while replacement
worker1854368 admitted RunAgent33572. Both had fresh SDK heartbeats and recent
CLI output. Recorded source/cohort/shared-capacity checks matched; old admission
was fenced, replacement admission was open, and no stop intent was recorded.
The old owner remained running under its original allowance. Detailed evidence
is in `real-agent-overlap.json` beside the other private receipts.

These are devcontainer operating checks. Native workflow-history replay was
not exercised. The missing primary
supervisor remains separately tracked in #6054. Later local source edits require
another snapshot before claiming current adoption.
