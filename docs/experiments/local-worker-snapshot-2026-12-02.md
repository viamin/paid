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
