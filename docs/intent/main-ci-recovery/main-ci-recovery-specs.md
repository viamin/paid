---
parent: PAID
prefix: MAIN-CI
---

# Main CI recovery specifications

- [x] **MAIN-CI-001** — Authenticated completed workflow/check events SHALL wake current-default-branch reconciliation; missed events SHALL be reconciled by polling, with exact repository, workflow, SHA and episode binding.
- [x] **MAIN-CI-002** — A verified required main failure SHALL retain redacted failure evidence and block ordinary automatic merges; missing or incomplete evidence SHALL never establish a healthy baseline.
- [x] **MAIN-CI-003** — Recovery SHALL deduplicate dispatch and bounded complete-workflow infrastructure retries that regenerate every shard receipt in the same attempt, preserve ordinary trust, budgets and authorization, and use a known-good executor with isolated candidate execution. A claimed retry SHALL NOT authorize coding against its stale failure evidence while its current outcome is active, successful or unavailable.
- [x] **MAIN-CI-004** — A recovery prompt SHALL require attribution from the last verified green revision, tested safe reverts or fix-forward work, failing examples and normal checks, without authorizing resets, force pushes or database rollback.
- [x] **MAIN-CI-005** — The recovery merge lane SHALL admit only the recorded episode's repair PR at its verified head and SHALL retain ordinary review and merge gates, including final credential fallback checks.
- [x] **MAIN-CI-006** — Only complete successful required verification of current repaired main SHALL clear the blocker and refresh the trusted baseline; stale or out-of-order events SHALL not release or recreate newer state. Resolving an episode SHALL archive its redacted evidence and clear its active failure examples and retry claims before a later episode starts.
- [x] **MAIN-CI-007** — Recovery state SHALL remain tenant-isolated and record observation, dispatch and verification times; disabled recovery SHALL neither reconcile failure state nor dispatch repair work; it SHALL NOT bypass independent final execution-scope authorization; reconciliation SHALL recheck active opt-in after locking and reloading the project, and dispatch SHALL refresh persisted opt-in before claiming work. Authorized project settings users SHALL be able to opt in only by providing required workflow paths and a known-good executor revision.
- [x] **MAIN-CI-008** — Final merge checks SHALL use current persisted recovery policy, state and repair-run provenance without stale query-cache results. Policy SHALL bind the same project, account and repository, including policy enabled after an object was loaded; missing or repointed projects SHALL fail closed.

- [x] **MAIN-CI-009** — With selective mode enabled in current default-branch policy, final merge authorization SHALL require one successful current-attempt execution-scope record. Selected evidence SHALL require healthy fully verified current main and matching current PR head. Enabled automatic recovery SHALL require the current tested base, an available executor and healthy current recovery state. Missing, conflicting, stale or unavailable evidence SHALL deny authorization. Recovery branch PRs SHALL execute full verification before admission to the recorded repair lane.
- [x] **MAIN-CI-012** — With automatic recovery disabled, Paid SHALL admit selected evidence only when the valid, reviewed selective policy explicitly opts into manual auto-merge and the latest required push workflows on the current default branch and their named jobs have passed with full test scope. An older tested base SHALL require verified ancestry, the same test-impact policy and full successful push verification at that base. Paid SHALL recheck the PR and default-branch identities after verification and deny selected merges while current evidence is missing, pending or failed.

- [x] **MAIN-CI-010** — When the running executor declares `PAID_EXECUTOR_REVISION`, merge-triggered automatic development updates SHALL preserve its checkout without fetching changed files or spawning an updater. Unpinned executors SHALL retain normal update behavior; deliberate operator adoption remains a separate operation.
  *Tests:* `spec/temporal/activities/trigger_dev_environment_update_activity_spec.rb`.
  *Code:* `Activities::TriggerDevEnvironmentUpdateActivity`.

- [x] **MAIN-CI-011** — Repeated periodic sweep requests SHALL retain at most one pending unclaimed delivery while allowing one trailing refresh during an active sweep. Completion, failure or transaction rollback SHALL permit a later refresh without deleting delivery history or bypassing current project eligibility.
