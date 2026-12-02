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
