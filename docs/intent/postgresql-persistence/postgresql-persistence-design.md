---
parent: PAID
prefix: POSTGRESQL-PERSISTENCE
---

# Low-Level Design: PostgreSQL Persistence

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment backfills the implemented persistence foundation described in
> `docs/rdrs/RDR-003-database-selection.md`.

## Purpose

Paid uses PostgreSQL as the primary persistence technology for application data,
tenant isolation, background-job backing stores, and database-native search and
indexing features.

## Shipped Architecture

The application schema uses PostgreSQL features directly: JSONB columns, GIN and
trigram indexes, full-text search, row-level security, and database-backed job
infrastructure. Rails remains on `db/schema.rb`, which is the canonical schema
artifact. PostgreSQL functions and triggers are handled through versioned `fx`
definitions, and CI rejects migration paths that dump a different `schema.rb`
than the checked-in canonical copy. Schema dumps sort columns alphabetically
by name in every environment, independent of their physical PostgreSQL order.
A dump-only connection wrapper supplies sorted columns to Rails while preserving
its rendering of definitions, constraints, and the existing `fx` integration.
The `fx` trigger query orders triggers by table OID and trigger name, making
same-table trigger serialization stable across schema load/dump round trips
without changing trigger definitions.
It omits the development-only `pg_stat_statements` extension from schema dumps
so local query monitoring does not become a production schema dependency.
The primary and cable databases own disjoint table sets. A static regression
check compares their checked-in schema files and rejects shared tables, so a
dump from a contaminated database cannot silently commit cable tables into
the primary schema.

Duplicate-index findings raised by the development PgHero Overview scanner
are resolved by dropping the covered index, never the covering one, through a
reversible concurrent migration that verifies a valid, non-partial covering
index exists in the catalog before removing anything; rollback re-creates the
dropped index.
`project_mcp_servers` relies on `idx_project_mcp_servers_unique` as its sole
`project_id` access path, and tables gaining a composite index whose leading
column matches an existing single-column index should not keep both.

The project MCP migration accepts only the original nonunique, non-partial
project-id btree prefix with default ordering and operator classes and no
included columns or NULL-distinctness change. With a target present, an
incompatible target definition or unsuitable coverer raises before mutation so
migration history cannot record a silent no-op. An already-removed target is idempotent; rollback
restores the prefix or verifies an existing valid exact definition. Removal may
discard an invalid original prefix behind a valid coverer, permitting recovery
from interrupted concurrent operations. Catalog regression
tests use an isolated schema and preserve the shared table's complete catalog.

Routine `bin/dev-update` setup and migration commands consume committed schema
artifacts without automatically dumping local database state back into them.
They set `PAID_SKIP_AUTO_SCHEMA_DUMP=1` only for those commands. Normal migration
development and explicit `db:schema:dump` retain Rails defaults. This prevents
local catalog differences from becoming auto-stashed edits that conflict with
later upstream migrations.

The complete-policy bootstrap repair is a frozen, transactional metadata
migration sourced from the migrated main policy catalog: 224 policies across
200 tables at revision `2fb3a7103`. It restores their full current predicates
and enable/force flags rather than replaying selected earlier migration
groups or treating the accounts policy as a completeness sentinel. Four
obsolete configuration-bundle policy variants are removed so they cannot
remain as permissive alternatives. Unrelated tables and their intentional
inactive or default-deny flags are untouched. No application rows are changed;
rollback does not reinstate missing or weaker security boundaries. Future
policy evolution remains in ordinary migrations and the canonical schema
dump, not a runtime policy-reinstallation mechanism.

Catalog parity does not override current migration intent. Strategy and
strategy-version policies retain the nonrecursive visibility established by
`FixStrategiesRlsInfiniteRecursion`: versions may read their strategy's scope,
but strategy visibility does not query versions or itself. Version ownership
is enforced separately by versioned `fx` triggers. A current version must
belong to its strategy, a parent version must belong to the same strategy,
and moving a version cannot invalidate existing current or parent references.
These structural guards also apply during explicit system access. Normal-role
zero-row reads cover every protected table, so a copied catalog cannot hide
recursive-policy failures behind isolated-table sampling.
Reference checks lock the referenced version against concurrent reassignment.
The repair refuses existing invalid references rather than modifying
application rows, and preserves the guards on rollback and schema bootstrap.

Corrective migration replay preserves current canonical table, index, foreign-key
and FX definitions alongside the tenant policy catalog. Reference-guard repair
replaces any already-installed FX triggers transactionally, so upgrading a
schema-loaded or newer database retains enforcement without duplicate-trigger
failures. Corrective rollback retains the current guards rather than
restoring weaker legacy enforcement.

Projects account-index cleanup retains the valid full nonunique
`(account_id, active)` btree coverer and removes only the original nonunique,
full default-btree account prefix. Changed target or coverer definitions fail
before removal; rollback restores or verifies a valid exact original prefix.
Tests own their schema and preserve shared rows, indexes and tenant policies.

Tenant isolation is enforced in PostgreSQL with helper functions driven by
`paid.current_account_id` and `paid.bypass_tenant_rls`. The application also
guards against unsafe runtime roles that would bypass those policies. The
tenant-context writer bypasses Rails's query cache for its parameterized
session-setting queries. The
database-backed CI workflows start their PostgreSQL service with the bootstrap
role, then create and use a dedicated non-superuser application role for Rails
database tasks. The shipped policy set does not just hide rows on reads; it also rejects
cross-tenant join rows and direct-account writes whose foreign keys point at a
different tenant. Pull-request implementation links require both issue foreign
keys to resolve to the current account and the same project. A project credential
transition accepts either a GitHub token or a GitHub App installation only when
it belongs to the project's account.
Explicitly global catalog rows needed by a tenant workflow are exposed through
read-only policies; tenant mutations remain project-scoped.
CI grants its dedicated test runtime role `CREATEROLE` so
RLS regression specs can create and revoke their restricted test role. The CI
role remains explicitly `NOSUPERUSER` and `NOBYPASSRLS`, matching the runtime
guard's safety boundary. CI test connections default to the application's
explicit system-access setting so independently opened test connections retain
the harness context; tenant-isolation examples set the value false before
asserting scoped behavior.
The browser-test Rack boundary restores that baseline after the complete request
scope unwinds, including errors. It does not install global executor callbacks
that mutate pooled session state during unrelated work or fixture teardown.
The browser regression server handles one request at a time because transactional
fixtures pin a single PostgreSQL session across threads. Its Rack boundary and
ActionCable worker callbacks share a reentrant fixture-session lock: an entire
HTTP request or Cable unit, including tenant cleanup, completes before another
can change that session's tenant settings. Each unit then returns the
connection its tenant cleanup leased outside the Rails executor, so a persistent
server or Cable thread checks out the next example's pinned session instead of
reusing one an earlier teardown unpinned. This applies only to the test harness.
System teardown closes browser transports and drains Cable workers before Rails
unpins the fixture connection and removes its thread lock, preventing late Cable
cleanup from racing the example's tenant restoration or the next fixture.
Application concurrency tests use independent connections instead of interleaving
tenant settings on that shared session.

The container-runtime provisioner applies that same boundary to agent test
services: bootstrap credentials administer PostgreSQL, while each run receives
a separate `NOSUPERUSER NOBYPASSRLS` application role owning its isolated
database. `CREATEDB` and `CREATEROLE` support database setup and restricted-role
regression tests; they do not grant superuser or tenant-policy bypass.

### Durable delivery-evidence reference inventory

POSTGRESQL-PERSISTENCE-055 owns the SQL-write and legacy-consumer checks below.

The delivery paths that can turn persisted provenance into closeout or merge
evidence have distinct ownership contracts. `shared_delivery_evidence_associations`
is owned by PARTIAL-CLOSEOUT-063: its account, project, target issue, source
pull request, authorizer, canonical URL, and merged revision are all bound to
one project; it intentionally does not authorize cross-project delivery.
`conflict_repair_scope_evidences` is owned by AUTO-MERGE-011: its account,
project, issue, producer run, optional requester, and revision hashes are
bound to the producer, and the merge gate rechecks that binding for legacy
rows. `design_artifact_associations` is owned by DESIGN-RECONCILIATION-001;
it records project-local reconciliation provenance with a repository-qualified
issue identity, not an acceptance-proof foreign key. Facet-confidence evidence
is owned by FACET-CONFIDENCE-002 and feeds confidence assessment rather than a
delivery or merge acceptance boundary. Each acceptance-proof table has a
restricted-role SQL write test and consumer-level legacy-row test where it has
a consumer; no broader operating-data cleanup is part of this inventory.

Sensitive GitHub tokens are encrypted at rest through Rails encrypted
attributes, and the token records retain change history through Logidze.

Knowledge search uses PostgreSQL text-search features (`tsvector`, `pg_trgm`,
GIN indexes, trigger-maintained search vectors) for the shipped full-text path.

Migration replay tests isolate their DDL in rollback-only transactions. Testing
a historical rollback must restore the exact pre-example catalog, including
policies and enable/force flags added by later migrations; replaying only an
older migration list is not sufficient cleanup for a randomized suite.

PgHero duplicate-index repairs remove only verified non-unique indexes
covered by a valid, non-partial B-tree index with the same leading columns.
Removal and recreation run concurrently; rollback restores the original
index definition while preserving the covering index and application rows.

Feature-intent design-PR cleanup verifies the exact original nonunique full
default-btree prefix and the valid full unique composite coverer on
`(feature_intent_id, pull_request_number)`. Changed definitions fail before
mutation; rollback restores or verifies the original prefix. Isolated-schema
regressions preserve shared rows and catalogs.

Project audit history excludes operational activity timestamps, cost/token totals,
and `updated_at` itself. Logidze retains each substantive version's timestamp in
its `ts` metadata, so ignoring `updated_at` prevents otherwise excluded writes
from appending timestamp-only versions. Business attributes and agent run counts
remain audited. The versioned projects trigger changes future recording only;
it does not compact or rewrite existing history. Its migration restores the
previous trigger on rollback (POSTGRESQL-PERSISTENCE-044).

Inline Logidze updates use typed row copies with a null journal for business-row
conversion, preserving hstore serialization while avoiding repeated conversion
of the existing history. Journal equality is checked separately when business
attributes are unchanged. Detached logging retains its original row shape.
The versioned function preserves filters, overflow fallback, timestamp and
history-management behavior; rollback restores v05 without rewriting stored
history (POSTGRESQL-PERSISTENCE-046).

Project uses Logidze's `ignore_log_data` option to omit history from ordinary
reads and locked reloads. Callers needing history opt in with `with_log_data`
or `reload_log_data`; database audit recording remains enabled. This avoids
transferring large historical payloads on operational reads without rewriting
history or changing tenant policies (POSTGRESQL-PERSISTENCE-045).

Quality metrics retain unique run/type and full prompt-history compound
indexes, including unscored metrics excluded from the partial recent-score
index. A concurrent migration removes only the redundant run and prompt-version
prefixes; concurrent rollback restores both. Other indexes, score data, foreign
keys and tenant policies remain intact.

Remediation-decision index cleanup removes only the nonunique account prefix
while retaining the valid full account/diagnosis-date budget lookup and all
other indexes. Migration guards reject a changed uniqueness contract or missing,
partial, invalid or differently keyed budget coverer before removing the prefix.
Rollback restores the original account index.

Prefix-redundant nonunique btree indexes are removed with reversible concurrent
migrations when a valid retained index has the redundant index's columns as its
leading key. The migration coverage verifies removal, rollback, reapplication,
and the retained lookup path before the canonical schema dump is updated.

Service-container metrics cleanup requires the original full nonunique
service-container btree prefix and a valid full nonunique composite coverer.
Changed prefix or coverer definitions fail before removal. Rollback restores
or verifies a valid exact original prefix. Tests own their schema, preserve
shared tables and retain a selective lookup-plan check over representative data.

Outcome-feedback history cleanup removes the redundant single-column
`outcome_feedback_id` index only while the valid full nonunique composite
coverer on `(outcome_feedback_id, occurred_at)` is present in the catalog, so
the feedback lookup and its ordered history keep their access path. A missing,
partial, unique, differently keyed or invalid coverer fails before mutation, as
does a changed redundant-index definition. Rollback restores the original
prefix or verifies an existing valid exact definition. Tests own their schema,
preserve the public catalog and check the retained lookup and ordered-history
plans over representative selective data.

Pull-request implementation-link cleanup removes the redundant single-column
`pull_request_id` index only while the valid full unique composite coverer on
`(pull_request_id, issue_id)` is present in the catalog, so the PR lookup keeps
its access path and the uniqueness contract is retained. A missing, partial,
nonunique, differently keyed or invalid coverer fails before mutation, as does
a changed redundant-index definition. Rollback restores the original prefix or
verifies an existing valid exact definition. Tests own their schema, preserve
the public catalog and check the retained lookup plan over representative
selective data.

Model-benchmark evidence cleanup removes the redundant single-column
`llm_model_id` index only while the valid full nonunique composite coverer on
`(llm_model_id, evaluated_at)` and the valid unique evidence-identity index are
present in the catalog, so benchmark-evidence lookups keep their access path
and the evidence identity stays unique. A missing, partial, unique, differently
keyed or invalid coverer fails before mutation, as does a missing, non-unique,
or invalid evidence-identity index and a changed redundant-index definition.
Rollback restores the original prefix or verifies an existing valid exact
definition. Tests own their schema, preserve the public catalog and check the
retained lookup plan over representative selective data.

## Deferred Work

Scale-triggered follow-ups identified in the RDR remain deferred: partitioning
large operational tables, explicit read-replica criteria, retention/archival
policies, and production `pg_stat_statements` monitoring. The development
PostgreSQL container preloads `pg_stat_statements` for PgHero's current query
stats; production monitoring remains operational evolution.
These steps are not blockers to the implemented PostgreSQL foundation.

### User scheduling cursor audit

The user-settings round-robin cursor is operational scheduling state, independent
of the user's selection mode, runner configuration and weights. Persist cursor
advancement normally but exclude `runner_round_robin_state` and `updated_at`
from version changes. Continue auditing preferences with timestamp metadata.
Use a versioned reversible trigger update; preserve all existing history without
compaction or rewriting old versions. The logger's business-row optimization
prevents retained historical cursor versions from dominating excluded writes.

## Redundant-index rollup

The 2026-11-29 rollup manifest maps each source PR and immutable head to its
migration version, targets and regression tests. Preserve migration identities
so previously applied repairs are not replayed under a new version. Generate
one canonical schema from the combined migrations; do not combine branch schema
dumps. Constraint repairs and application changes remain separate.

Combined acceptance compares indexes, rows, constraints, RLS flags, policies,
triggers and functions before removal and after reverse rollback. Historical
schema-creation tests replay through Rails inside rollback-only fixture DDL
transactions. Target tests restore their initial catalog state even on failure.
Source finding issues remain open until the operating dev database verifies
adoption. Consolidation does not constitute live catalog acceptance.

The review-dependency build identity index is a valid unique btree on
`project_id, dependency_key`, so it supplies the project-id prefix lookup after
the redundant nonunique project-id index is removed. The migration refuses to
remove a changed or invalid index definition and uses concurrent operations in
both directions.

Outcome feedback keeps a valid nonunique btree on
`(project_id, submitted_at)`, whose leading `project_id` key supplies the
project-scoped feedback lookup the redundant single-column project index
provided. The migration removes only the redundant prefix, requires the retained
composite coverer to be a valid full nonunique btree before it touches the
catalog, and restores the original prefix on rollback. Representative plans
confirm that project-scoped lookups and project-scoped submissions ordered by
`submitted_at` both use the retained composite index afterwards.

### Retained constraint validation

Seven catalog repairs validate existing references on dispatch circuit breakers,
projects, chat sessions and feature-intent decisions, plus the delegation-posture
level check. They preserve rows, reference targets, predicates and delete actions,
including the probe reference's `ON DELETE SET NULL`. Invalid existing rows make
validation fail rather than being removed or rewritten. Rollback is a no-op that
retains the validated constraints without reissuing catalog validation, because
the validation calls are not reversible command-recorder operations. Each
original Rails-generated migration and its two
catalog regression examples remain separately traceable; canonical schema changes
come from Rails dumping the migrated isolated database.

Knowledge-chunk cleanup validates both original prefix definitions before
removing either behind the exact valid retained compound index. Rollback
checks every existing target before recreating missing prefixes, so catalog
drift cannot leave a partially restored repair. Tests use isolated schemas.
