---
parent: PAID
prefix: MUTATION-CI
---

# Mutation test CI

A lightweight scope job classifies the complete PR diff on trusted ready PRs.
The workflow has no PR path filter: its aggregate ready gate must report even
when mutation testing is unrelated. Drafts allocate neither the scope runner nor
mutation services. The incremental job allocates PostgreSQL and installs Ruby
dependencies only when scope reports relevant changes.

Both mutation jobs take their PostgreSQL server image from the shared toolchain
pin group, so a pinned server version moves the mutation services together with
every other workflow, and the client they install matches that server's major
version.

All application and spec Ruby files, shared test fixtures/support, configuration,
libraries, database inputs, dependency/toolchain pins, mutation configuration,
RSpec/Rails launchers and the workflow are relevant. Other documentation and
frontend-only changes are unrelated. These conservative groups retain shared
Ruby dependencies without maintaining a semantic call graph in YAML. Tests derive
each configured subject's definition file and exercise the actual classifier.

The classifier uses a NUL-delimited diff between the event's explicit base and
head commits with rename detection disabled, so deletions and both rename sides
participate without requiring a local merge base. Scope fetches only the event
base and head commits; the incremental job maps that base to its comparison ref
rather than fetching the complete repository history. An unavailable diff fails scope.
The ready gate accepts an incremental skip only after successful scope with an
explicit unrelated result; failed or missing scope cannot establish readiness.

The daily full mutation run remains unfiltered. Incremental execution still uses
Mutant's diff selection; dependency or test changes alone can select no changed
subjects. This routing does not introduce full mutation coverage for those PRs.
