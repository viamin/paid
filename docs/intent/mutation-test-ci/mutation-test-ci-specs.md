---
parent: PAID
prefix: MUTATION-CI
---

# Mutation test CI specifications

- [x] **MUTATION-CI-001** — When a PR changes neither a configured mutation subject nor included test, runtime, dependency, or workflow inputs, CI SHALL skip the incremental mutation runner and services after an explicit unrelated result from lightweight ready-stage scope; the aggregate ready gate SHALL still report.
- [x] **MUTATION-CI-002** — When the daily full mutation schedule fires, CI SHALL retain the existing full mutation run without a path filter.
- [x] **MUTATION-CI-003** — When the configured mutation subject classes change, regression checks SHALL require reviewing their scope-classifier coverage.

- [x] **MUTATION-CI-004** — Unavailable, failed or missing scope SHALL fail ready validation; only successful scope with explicit unrelated inputs SHALL authorize a skipped incremental job.
