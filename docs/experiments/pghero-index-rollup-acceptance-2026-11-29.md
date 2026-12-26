# Redundant-index rollup acceptance — 2026-11-29

The rollup consolidates 160 source PRs and 190 index removals. The
[source manifest](pghero-index-rollup-2026-11-29.json) records source heads,
original and consolidated migration hashes, migration versions, regression
spec hashes, finding issues and exclusions. PR #5909 duplicates #5708 and
adds no migration to this rollup.

## Revision and environment

Base revision: `43041d534b90a71c353c3be6d9b3a3cb263f41bc`.
Tests used the exact migration and spec bytes identified in the manifest.
The rollup branch retains those bytes in its final commits.

Acceptance ran in private devcontainer containers with PostgreSQL 16.15,
a normal NOSUPERUSER/NOBYPASSRLS application role, no external network,
no host mounts and no operating database credentials. The full migration
final suite used a 1.5 GiB database memory limit and a fresh synthetic database.
An earlier 384 MiB broader-suite run encountered database OOM restarts
and was discarded. The only operating environment remains local development;
this work did not migrate that database or deploy another environment.

## Results

- Combined migration replay: 160 up, reverse down, all passed.
- Up removed exactly the 190 declared nonunique indexes.
- Rows, constraints, RLS flags, policies, triggers and functions matched
  their pre-migration catalog and data snapshots exactly.
- Down restored all original index definitions exactly, with every other
  catalog and row snapshot unchanged. The fixture contained 65 synthetic rows.
- Reapplication through Rails `db:migrate` passed and generated `db/schema.rb`.
  The dump removes exactly the declared indexes. Two existing trigger blocks
  change position in the generated dump; their definitions are identical.
- Target specs, seed `20261129`: **225 examples, 0 failures**. Complete catalog
  and row snapshots before and after the target run matched exactly.
- Historical table-creation fixtures, seed `716`: **22 examples, 0 failures**.
  Indexes, rows, constraints, RLS flags, policies, triggers and functions
  matched exactly before and after all nine additional fixtures.
- Full `spec/migrations` suite, seed `4917`: **452 examples, 0 failures**.
- `bin/lint --staged`: passed. Normal commit hooks remain enabled.
- LID coherence: completed with existing repository-wide warnings; neither
  new EARS identifier is a reverse orphan.

The target fixtures arrange legacy indexes when the current schema omits
them, then restore their initial presence. Historical creation specs replay
through Rails inside rollback-only DDL transactions, retaining later schema
objects. Assertions about coverers, index definitions and row preservation
remain in the target specs. Nine additional historical table-creation fixtures
now roll back their DDL instead of reconstructing outdated indexes and tenant
policies after each example. The pre-fix broader run reintroduced 20 removed indexes and lost three
table RLS/policy sets. The repaired fixtures preserve those objects exactly.
SQL rejection cases use savepoints so expected
constraint errors do not abort the enclosing fixture transaction.

## Handoff

The draft rollup requires GitHub CI and independent review before merge.
Original finding issues remain open and point to the rollup for implementation;
their acceptance requires verification in the operating dev catalog after
adoption. Superseding an original PR is conditional on its exact head remaining
unchanged and having no active agent run. Application changes, constraint
validation and the manifest's active/problematic PR exclusions remain separate.
