---
parent: PAID
prefix: SPECIALIZED-CI
---

# Specialized CI scheduling

The existing lint job classifies the complete PR diff before dependency setup.
It uses a NUL-delimited, rename-disabled Git diff against the merge base, so both
sides of renames and deleted paths participate. An unavailable diff fails lint;
unknown coverage never becomes an unrelated-change result. Pushes to main select
all specialized checks without needing a PR diff.

Pact verification, Schemathesis, migration replay, and performance benchmarks
depend on successful lint and their change output. Existing trusted-author gates,
services, test commands, and failure reporting remain intact. No detector runner
is added. A lint failure stops dependent setup and remains a failing CI check.

## Included inputs

The detector writes one explicit Boolean per capability. Pact provider
verification and Schemathesis share the API-contract Boolean because both boot
and exercise the documented provider, while migration replay and benchmarks
have their own Boolean. A JavaScript package manifest or lockfile alone is not
an input to any of these Ruby-provider, persistence, or benchmark jobs.

- Shared boot configuration, Ruby runtime dependencies (`Gemfile` and
  `Gemfile.lock`), toolchain pins, executable scripts, Docker boot files, and
  CI workflow changes select every specialized check. These are cross-cutting
  inputs whose effect cannot be safely partitioned further.
- Library files retain every specialized check: initializers load shared Ruby
  helpers during migration boot, and rake tasks can alter replay behavior.
- Database files retain every specialized check. Provider checks load the schema,
  so database changes can affect API contracts as well as replay and benchmarks.
- Application runtime files select API-contract verification and performance
  benchmarks.
- API schemas, Pacts, and Schemathesis constraints select API-contract
  verification only. Benchmark scripts, performance specs, and baseline
  documents select performance only.
- Documentation outside those input directories, unrelated specs, and narrow
  JavaScript dependency manifests select none. Renames and deletions are
  evaluated as paths on both sides, so removing an affected input retains its
  applicable check.

The ready gate accepts a skipped specialist only when its corresponding
detector output is explicitly `false`; a missing output, selected check that
failed, or selected check that did not run fails the gate. This preserves the
distinction between an intentional irrelevant-job skip and unavailable change
evidence.

These conservative runtime groups avoid maintaining a call graph in YAML. They
can select more work than necessary, but do not narrow runtime dependencies to
API controllers alone. Full main-branch checks remain the integration backstop.
