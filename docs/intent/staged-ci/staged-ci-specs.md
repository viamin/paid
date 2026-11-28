---
parent: PAID
prefix: STAGED-CI
---

# Staged CI specifications

- [x] **STAGED-CI-001** — When a project opts into staged CI, non-draft scans SHALL require current-head successful aggregate gates from GitHub Actions and SHALL treat missing, skipped, neutral, pending, stale, or superseded evidence as incomplete coverage.
- [x] **STAGED-CI-002** — When the provider reports a draft PR, a configured deferred CI review SHALL not prevent draft exit; non-draft reviews SHALL retain their success requirement.
- [x] **STAGED-CI-003** — Before every automatic merge request, including credential fallback, dependency updates, and releases, Paid SHALL revalidate configured ready evidence for the expected head and SHALL fail closed on unavailable evidence.
- [x] **STAGED-CI-004** — When a project has no staged CI policy, Paid SHALL preserve its existing behavior; malformed policy SHALL fail validation and SHALL never establish ready coverage.
- [x] **STAGED-CI-005** — When a PR becomes ready or its non-draft head changes, workflows SHALL execute deferred validation and successful aggregate gates; drafts SHALL allocate no runner for deferred jobs, while main and scheduled validation remain available.
- [x] **STAGED-CI-006** — When project review settings are edited, web and agent interfaces SHALL preserve explicit staged CI policy unless the authorized edit changes it.

- [x] **STAGED-CI-007** — Static lint, Fasterer and dependency/security audit jobs SHALL retain their checks while excluding installation of the native Temporal SDK; runtime checks and normal development SHALL retain the SDK.
