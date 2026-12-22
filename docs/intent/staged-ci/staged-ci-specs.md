---
parent: PAID
prefix: STAGED-CI
---

# Staged CI specifications

- [x] **STAGED-CI-001** — When a project opts into staged CI, non-draft scans SHALL require current-head successful aggregate gates from GitHub Actions and SHALL treat missing, skipped, neutral, pending, stale, or superseded evidence as incomplete coverage.
- [x] **STAGED-CI-002** — When the provider reports a draft PR, a configured deferred CI review SHALL not prevent draft exit; non-draft reviews SHALL retain their success requirement.
- [x] **STAGED-CI-003** — Before every automatic merge request, including credential fallback, dependency updates, and releases, Paid SHALL refresh persisted project policy without reusing query-cache results and revalidate configured ready evidence for the expected head, including policy enabled after the project instance loaded; unavailable policy or evidence, or a deleted or repointed project, SHALL block merging of the previously observed repository.
- [x] **STAGED-CI-004** — When a project has no staged CI policy, Paid SHALL preserve its existing behavior; malformed policy SHALL fail validation and SHALL never establish ready coverage.
- [x] **STAGED-CI-005** — When a PR becomes ready or its non-draft head changes, workflows SHALL execute deferred validation and successful aggregate gates; drafts SHALL allocate no runner for deferred jobs, while main and scheduled validation remain available.
- [x] **STAGED-CI-006** — When project review settings are edited, web and agent interfaces SHALL preserve explicit staged CI policy unless the authorized edit changes it.

- [x] **STAGED-CI-007** — Static lint, Fasterer, dependency/security audit, combined coverage aggregation and agent-image metadata jobs SHALL retain their checks while excluding installation of the native Temporal SDK; runtime checks and normal development SHALL retain the SDK.

- [x] **STAGED-CI-008** — During CodeQL migration, an explicit repository-owned rehearsal flag SHALL select analysis without uploading, while unset or false SHALL select published analysis; invalid flag values SHALL fail. The existing default scanner SHALL remain enabled and verified during rehearsal, and uploaded replacement results SHALL be verified before enabling staged project policy.

- [x] **STAGED-CI-009** — When a PR is converted back to draft, CI SHALL cancel superseded validation without allocating new core-check runners for that conversion; a later ready transition SHALL run core and deferred validation normally.

- [x] **STAGED-CI-010** — When a newer Actions run supersedes validation at the same PR head, scanning and final merge checks SHALL exclude older native check runs only with complete repository-scoped, exact-head workflow evidence proving supersession. Current failures, cancellations, pending or approval-blocked runs, third-party checks, and unknown or incomplete provenance SHALL remain blocking; required ready gates SHALL belong to the current workflow inventory.

- [x] **STAGED-CI-011** — Artifact validation SHALL compare the immutable event head against the named base resolved from the complete checkout's fetched origin refs, reject missing or invalid reference objects, and exclude accepted base imports from the PR delta while preserving file-count, forbidden-path, binary and deletion-remediation checks.
- [x] **STAGED-CI-012** — When a non-draft CI ready gate evaluates specialist jobs, it SHALL accept a skipped job only when the corresponding lint detector explicitly reports it irrelevant; absent detector evidence, a failed selected job, or a selected job that did not execute SHALL fail readiness.

- [x] **STAGED-CI-013** — When the repository pins `github/codeql-action` steps, every pin SHALL resolve to the same release and dependency updates SHALL move all such pins together, so a partial bump cannot fail analysis with a version mismatch.
