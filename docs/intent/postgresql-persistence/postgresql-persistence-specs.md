# EARS Specs: PostgreSQL Persistence

> Testable claims for the implemented PostgreSQL persistence layer. Status
> markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code (`grep -r POSTGRESQL-PERSISTENCE-001`).

## Tenant Isolation

- [x] **POSTGRESQL-PERSISTENCE-001** — Tenant-scoped Paid data SHALL be
  isolated in PostgreSQL by row-level security policies keyed from
  `paid.current_account_id`, and tenant-scoped reads without tenant context
  SHALL return no tenant rows. When PostgreSQL transiently returns no result
  while setting that context, the application SHALL retry the parameterized
  setting query once and SHALL raise a repeated failure.
  *Tests:* `spec/security/tenant_context_spec.rb`,
  `spec/services/tenant_context_unit_spec.rb`.
  *Code:* `EnableTenantRowLevelSecurity`, `TenantContext`.

- [x] **POSTGRESQL-PERSISTENCE-002** — The application runtime SHALL reject
  PostgreSQL roles with `SUPERUSER` or `BYPASSRLS` privileges so application
  traffic cannot silently bypass tenant RLS. CI SHALL use a dedicated
  `NOSUPERUSER NOBYPASSRLS` role and MAY grant it `CREATEROLE` only to create
  and revoke restricted roles required by tenant-RLS regression specs. CI test
  connections SHALL default to the explicit application system-access setting;
  tenant-isolation tests SHALL set it false before asserting scoped behavior.
  *Tests:* `spec/config/ci_workflow_file_spec.rb`,
  `spec/security/tenant_context_spec.rb`.
  *Code:* `Database::RuntimeRoleGuard`, `.github/workflows/ci.yml`.

- [x] **POSTGRESQL-PERSISTENCE-006** — Tenant RLS policies SHALL reject
  cross-tenant writes for direct account rows, join rows, and project-owned
  records, while allowing a project to replace its account-owned GitHub token
  with its account-owned GitHub App installation. Explicitly global catalog
  records required by a tenant workflow SHALL be readable without granting
  tenant mutation access, instead of relying on application checks alone.
  *Tests:* `spec/security/tenant_context_spec.rb`,
  `spec/requests/knowledge/context_intake_spec.rb`.
  *Code:* `EnableTenantRowLevelSecurity`,
  `AllowTenantReadsOfGlobalContextIntakeQuestions`, `TenantContext`.

- [x] **POSTGRESQL-PERSISTENCE-055** — Durable evidence and provenance tables
  SHALL enforce their account, project, producer, requester and revision
  references on raw SQL writes by an actual `NOSUPERUSER NOBYPASSRLS` role.
  Where a consumer accepts persisted evidence, it SHALL independently reject
  legacy malformed references rather than treating an insertion guard as proof
  of historic row validity. Associations explicitly authorized across projects
  retain their owning contract.
  *Tests:* `spec/security/tenant_context_spec.rb`,
  `spec/services/pull_requests/conflict_repair_scope_gate_spec.rb`,
  `spec/models/shared_delivery_evidence_association_spec.rb`.
  *Code:* `SecureConflictRepairScopeEvidences`,
  `EnforceConflictRepairScopeEvidenceRevision`, `ConflictRepairScopeEvidence`,
  `EnableTenantRlsOnSharedDeliveryEvidenceAssociations`,
  `SharedDeliveryEvidenceAssociation`.

- [x] **POSTGRESQL-PERSISTENCE-031** — Pull-request implementation links SHALL
  force row-level security. Tenant reads SHALL expose only links whose pull
  request and source issue belong to the current account, and direct writes
  SHALL require both issues to belong to the same project.
  *Tests:* `spec/security/tenant_context_spec.rb`.
  *Code:* `CreatePullRequestImplementationLinks`.

- [x] **POSTGRESQL-PERSISTENCE-008** — When a data migration reads or writes
  account-less global records on tenant-scoped tables, it SHALL run under
  `TenantContext.with_system_access` so row locks and writes are not rejected by
  the tenant write policies that deliberately exclude global rows.
  *Tests:* `spec/migrations/sync_issue_implementation_prompt_remove_safety_rules_spec.rb`.
  *Code:* `SyncIssueImplementationPromptRemoveSafetyRules`,
  `SyncCreateGithubIssuePromptClarificationFix`, `TenantContext`.

## Encrypted and Audited Credentials

- [x] **POSTGRESQL-PERSISTENCE-003** — Stored GitHub tokens SHALL be encrypted
  at rest and their configuration records SHALL retain change history through
  Logidze.
  *Tests:* `spec/models/github_token_spec.rb`.
  *Code:* `GithubToken`.

## PostgreSQL-Native Search

- [x] **POSTGRESQL-PERSISTENCE-004** — Knowledge full-text search SHALL use
  PostgreSQL-maintained `tsvector` data and concurrent GIN/trigram indexes so
  existing rows are searchable after deploy without requiring a separate search
  service.
  *Code:* `AddTextSearchToKnowledge`.

- [D] **POSTGRESQL-PERSISTENCE-005** — When operational scale thresholds are
  reached, the persistence layer SHALL document the shipped partitioning,
  retention, replica, and query-observability strategy in this segment.

## Canonical Schema Dump

- [x] **POSTGRESQL-PERSISTENCE-007** — Replaying migrations in CI SHALL dump a
  `db/schema.rb` identical to the checked-in canonical schema, and PostgreSQL
  helper functions included in the schema dump SHALL be backed by versioned
  `fx` definitions instead of unmanaged auto-discovery.
  *Tests:* `spec/config/ci_database_workflow_file_spec.rb`,
  `spec/migrations/canonicalize_schema_dump_metadata_spec.rb`.
  *Code:* `CanonicalizeSchemaDumpMetadata`, `db/functions/paid_current_account_id_v01.sql`,
  `db/functions/paid_tenant_bypass_v01.sql`.

- [x] **POSTGRESQL-PERSISTENCE-009** — When Rails dumps the schema in any
  environment, it SHALL emit non-primary-key columns alphabetically by name
  regardless of physical database column order, preserving column definitions,
  indexes, constraints, and `fx` functions and triggers. It SHALL order triggers
  by table OID and trigger name without changing their definitions. Repeated dumps
  of the same database SHALL be identical.
  *Tests:* `spec/config/schema_column_order_spec.rb`.
  *Code:* `config/initializers/schema_column_order.rb`.

- [x] **POSTGRESQL-PERSISTENCE-010** — The checked-in primary and cable schema
  artifacts SHALL define disjoint table sets. CI SHALL reject a table appearing
  in both artifacts, independent of migration replay or live database state.
  *Tests:* `spec/config/schema_database_isolation_spec.rb`.
  *Code:* `db/schema.rb`, `db/cable_schema.rb`.

- [x] **POSTGRESQL-PERSISTENCE-011** — When `bin/dev-update` runs setup or
  migrations, it SHALL disable automatic schema dumping for those commands
  without discarding local edits. Normal migration commands SHALL retain
  automatic dumping, and explicit schema dumps SHALL remain available.
  *Tests:* `spec/config/active_record_automatic_schema_dump_spec.rb`, `spec/lib/dev_update_spec.rb`.
  *Code:* `config/initializers/automatic_schema_dump.rb`, `bin/dev-update`.

- [x] **POSTGRESQL-PERSISTENCE-012** — When Rails writes or loads the canonical
  `db/schema.rb`, it SHALL preserve PostgreSQL row-level-security enable/force
  flags and policy definitions for every dumped table, including tenant-scoped
  maintenance reports, findings, and occurrences. A schema-loaded database
  SHALL therefore enforce the same tenant read and write boundary as its
  migration-created counterpart.
  Repairing a partial bootstrap SHALL restore the complete current policy
  predicates and flags even when the accounts baseline already exists; older
  permissive policy variants SHALL NOT remain alongside the current policy.
  *Tests:* `spec/config/schema_column_order_spec.rb`,
  `spec/migrations/restore_complete_tenant_policy_catalog_spec.rb`,
  `spec/security/tenant_context_schema_bootstrap_spec.rb`.
  *Code:* `SchemaRowLevelSecurity`, `RestoreTenantRlsPoliciesAfterSchemaBootstrap`,
  `RestoreCompleteTenantPolicyCatalog`.

- [x] **POSTGRESQL-PERSISTENCE-013** — Normal non-superuser/NOBYPASSRLS
  application connections SHALL be able to plan reads of every protected
  table without recursive policy failures. Strategy policies SHALL preserve
  tenant-scoped writes and own/global reads. Database guards SHALL reject
  current-version and parent-version references to another strategy, including
  reassignment of a version with bound dependents, without relying on recursive
  policy subqueries or bypassable model validation. A repair SHALL reject
  pre-existing invalid references without modifying application rows. Guards
  SHALL apply during explicit system access and survive schema bootstrap.
  *Tests:* `spec/security/strategy_tenant_policies_spec.rb`,
  `spec/security/strategy_reference_concurrency_spec.rb`,
  `spec/migrations/restore_nonrecursive_strategy_tenant_policies_spec.rb`,
  `spec/migrations/restore_complete_tenant_policy_catalog_spec.rb`.
  *Code:* `RestoreNonrecursiveStrategyTenantPolicies`, strategy reference `fx`
  functions and triggers.

- [x] **POSTGRESQL-PERSISTENCE-044** — Project audit history SHALL ignore
  timestamp-only touches and the existing excluded operational fields, including
  when those writes change `updated_at`. Business attributes and agent run counts
  SHALL remain audited with version timestamp metadata. Updating or rolling back
  the trigger SHALL preserve existing history; rollback SHALL restore the prior
  audit behavior.
  *Tests:* `spec/migrations/exclude_project_audit_timestamp_changes_spec.rb`.
  *Code:* `ExcludeProjectAuditTimestampChanges`, `logidze_on_projects_v03.sql`.

- [x] **POSTGRESQL-PERSISTENCE-046** — For inline audit updates, business-row
  JSON and hstore conversion SHALL exclude the journal payload. Typed changes,
  timestamp metadata, include/exclude filters, overflow fallback, compaction,
  debounce, manual history changes and detached logging SHALL preserve existing
  behavior. A reversible function update SHALL preserve existing histories.
  *Tests:* `spec/migrations/optimize_logidze_business_row_conversions_spec.rb`.
  *Code:* `OptimizeLogidzeBusinessRowConversions`, `logidze_logger_v06.sql`.

- [x] **POSTGRESQL-PERSISTENCE-047** — User-settings audit history SHALL ignore
  round-robin scheduling cursor changes and timestamp-only touches while
  persisting those fields normally. Preference changes SHALL remain audited
  with version timestamp metadata. Trigger updates and rollback SHALL preserve
  existing history; rollback SHALL restore auditing of cursor changes.
  *Tests:* `spec/migrations/exclude_user_settings_operational_audit_changes_spec.rb`.
  *Code:* `ExcludeUserSettingsOperationalAuditChanges`,
  `logidze_on_user_settings_v02.sql`.

- [x] **POSTGRESQL-PERSISTENCE-045** — Ordinary Project reads, including locked
  reloads, SHALL omit audit history while retaining business attributes. Explicit
  `with_log_data` and `reload_log_data` access SHALL retain complete history and
  tenant enforcement. Loading history SHALL preserve pending business changes;
  audit triggers SHALL continue recording substantive changes.
  *Tests:* `spec/models/project_history_loading_spec.rb`.
  *Code:* `Project`.

- [x] **POSTGRESQL-PERSISTENCE-014** — When a regression test replays a
  historical schema migration, it SHALL execute through Rails and
  roll back fixture DDL, preserving rows, indexes, constraints, policies and triggers.
  *Tests:* `spec/migrations/create_strategies_and_strategy_versions_spec.rb`,
  `spec/migrations/create_configuration_bundles_spec.rb`, and historical spec
  paths in `docs/experiments/pghero-index-rollup-2026-11-29.json`.

- [x] **POSTGRESQL-PERSISTENCE-022** — When a migration removes a PgHero-reported
  redundant non-unique index, it SHALL preserve the verified covering index
  and application rows, use concurrent index operations, and recreate the
  original index definition on rollback.
  *Tests:* Duplicate-index repair migration specs carrying this ID.

- [x] **POSTGRESQL-PERSISTENCE-028** — Removing redundant quality-metric run
  and prompt-version prefixes SHALL preserve run/type uniqueness, full prompt
  history including unscored metrics, the partial recent-score index, all other
  indexes, score data, foreign keys and tenant policies. Removal and rollback
  SHALL use concurrent index operations.
  *Tests:* `spec/migrations/remove_redundant_quality_metric_indexes_spec.rb`,
  `spec/models/quality_metric_spec.rb`,
  `spec/services/quality_metrics/trend_analysis_spec.rb`,
  `spec/services/prompt_evolution/sample_runs_spec.rb`.
  *Code:* `RemoveRedundantQualityMetricIndexes`.

- [x] **POSTGRESQL-PERSISTENCE-029** — The redundant-index migrations listed
  in `docs/experiments/pghero-index-rollup-2026-11-29.json` SHALL remove only
  their declared nonunique indexes, retain covering indexes, rows, constraints
  and tenant policies, and restore the original index definitions on rollback.
  Target regression tests SHALL preserve the catalog state present before each example.
  *Tests:* Per-target `spec/migrations/` paths in the rollup manifest.
  *Code:* Versioned `db/migrate/` paths in the rollup manifest.

- [x] **POSTGRESQL-PERSISTENCE-030** — Removing the redundant
  `review_dependency_builds.project_id` index SHALL retain the valid unique
  `project_id, dependency_key` btree index, preserve rows and project lookup
  access, and restore the original single-column index definition on rollback.
  *Tests:* `spec/migrations/remove_redundant_review_dependency_build_project_index_spec.rb`.
  *Code:* `RemoveRedundantReviewDependencyBuildProjectIndex`.

- [x] **POSTGRESQL-PERSISTENCE-048** — The dispatch circuit breaker
  `last_probe_run_id` foreign key SHALL validate existing references without
  changing rows or its `ON DELETE SET NULL` behavior. Migration rollback
  SHALL preserve the validated foreign key without reissuing catalog
  validation.
  *Tests:* `spec/migrations/validate_dispatch_circuit_breakers_last_probe_run_foreign_key_spec.rb`.
  *Code:* `ValidateDispatchCircuitBreakersLastProbeRunForeignKey`.

- [x] **POSTGRESQL-PERSISTENCE-049** — The `projects.github_installation_id` foreign key
  SHALL validate existing references without changing rows or its reference
  definition. Migration rollback SHALL preserve the validated foreign key
  without reissuing catalog validation.
  *Tests:* `spec/migrations/validate_projects_github_installation_foreign_key_spec.rb`.
  *Code:* `ValidateProjectsGithubInstallationForeignKey`.

- [x] **POSTGRESQL-PERSISTENCE-050** — The `projects.git_push_fallback_token_id` foreign key
  SHALL validate existing references without changing rows or its reference
  definition. Migration rollback SHALL preserve the validated foreign key
  without reissuing catalog validation.
  *Tests:* `spec/migrations/validate_projects_git_push_fallback_token_foreign_key_spec.rb`.
  *Code:* `ValidateProjectsGitPushFallbackTokenForeignKey`.

- [x] **POSTGRESQL-PERSISTENCE-051** — The `chat_sessions.clarifying_question_issue_id` foreign key
  SHALL validate existing references without changing rows or its reference
  definition. Migration rollback SHALL preserve the validated foreign key
  without reissuing catalog validation.
  *Tests:* `spec/migrations/validate_chat_sessions_clarifying_question_issue_foreign_key_spec.rb`.
  *Code:* `ValidateChatSessionsClarifyingQuestionIssueForeignKey`.

- [x] **POSTGRESQL-PERSISTENCE-052** — The `feature_intent_decisions.source_agent_run_id` foreign key
  SHALL validate existing references without changing rows or its reference
  definition. Migration rollback SHALL preserve the validated foreign key
  without reissuing catalog validation.
  *Tests:* `spec/migrations/validate_feature_intent_decisions_source_agent_run_foreign_key_spec.rb`.
  *Code:* `ValidateFeatureIntentDecisionsSourceAgentRunForeignKey`.

- [x] **POSTGRESQL-PERSISTENCE-053** — The `chat_sessions.feature_intent_id` foreign key
  SHALL validate existing references without changing rows or its reference
  definition. Migration rollback SHALL preserve the validated foreign key
  without reissuing catalog validation.
  *Tests:* `spec/migrations/validate_chat_sessions_feature_intent_foreign_key_spec.rb`.
  *Code:* `ValidateChatSessionsFeatureIntentForeignKey`.

- [x] **POSTGRESQL-PERSISTENCE-054** — The project delegation posture level check
  SHALL validate existing rows without changing its allowed-level predicate or
  application data. Rollback SHALL preserve the validated check without
  reissuing catalog validation.
  *Tests:* `spec/migrations/validate_project_delegation_postures_level_constraint_spec.rb`.
  *Code:* `ValidateProjectDelegationPosturesLevelConstraint`.

- [x] **POSTGRESQL-PERSISTENCE-PROJECT-MCP-SERVER-INDEX-001** — When removing
  the redundant project_mcp_servers project-id index, the migration SHALL
  verify the original nonunique full default-btree prefix definition and a
  valid full unique btree coverer on (project_id, mcp_server_definition_id)
  before concurrent removal. It SHALL reject incompatible target or coverer
  definitions without mutation, restore the exact prefix on rollback, reject
  an incompatible or invalid existing rollback target, preserve records and other indexes,
  and permit reapplication. Migration tests SHALL own their schema and leave
  the shared project_mcp_servers catalog unchanged.
  *Tests:* `spec/migrations/remove_project_mcp_servers_project_id_index_spec.rb`.
  *Code:* `RemoveProjectMcpServersProjectIdIndex`.

- [x] **POSTGRESQL-PERSISTENCE-042** — When removing the redundant
  `remediation_decisions` account index, the migration SHALL preserve records
  and all other index definitions, require the original nonunique account key
  and a valid full btree budget coverer on `(account_id, diagnosis_attempted_on)`,
  reject incompatible catalog changes before removal, restore the original
  index on rollback and permit reapplication.
  *Issue:* #5863.
  *Tests:* `spec/migrations/remove_redundant_remediation_account_index_spec.rb`.
  *Code:* `RemoveRedundantRemediationAccountIndex`.

- [x] **POSTGRESQL-PERSISTENCE-PROJECT-ACCOUNT-INDEX-001** — When removing
  the redundant projects account index, the migration SHALL require the original
  nonunique full default-btree prefix and a valid full nonunique btree coverer
  on `(account_id, active)` before concurrent removal. It SHALL reject changed
  target or coverer definitions without mutation, restore or verify a valid
  original prefix on rollback, preserve records and other indexes, and permit
  reapplication. Tests SHALL own their schema and preserve the public catalog.
  *Tests:* `spec/migrations/remove_redundant_projects_account_id_index_spec.rb`.
  *Code:* `RemoveRedundantProjectsAccountIdIndex`.

- [x] **POSTGRESQL-PERSISTENCE-SERVICE-METRICS-INDEX-001** — When removing the redundant
  `service_container_metrics` service-container index, the migration SHALL
  require the original nonunique full default-btree prefix and a valid full
  nonunique btree coverer on `(service_container_id, recorded_at)` before
  concurrent removal. It SHALL reject incompatible catalog definitions without
  mutation, restore the original prefix on rollback, reject an incompatible or
  invalid existing rollback target, preserve rows and other indexes, and permit
  reapplication. Isolated-schema tests SHALL preserve the public catalog and
  verify the retained lookup plan with representative selective data.
  *Tests:* `spec/migrations/remove_redundant_service_container_metrics_index_spec.rb`.
  *Code:* `RemoveRedundantServiceContainerMetricsIndex`.

- [x] **POSTGRESQL-PERSISTENCE-FEATURE-INTENT-DESIGN-PR-INDEX-001** — When removing the feature-intent
  design-PR prefix index, the migration SHALL verify the original full nonunique
  default-btree target and a valid full unique btree coverer on
  `(feature_intent_id, pull_request_number)` before concurrent removal. It SHALL
  reject changed definitions without mutation, restore or verify the original
  valid prefix on rollback, and permit reapplication while preserving records
  and other indexes. Tests SHALL own their schema and preserve public catalogs.
  *Tests:* `spec/migrations/remove_redundant_index_for_pg_hero5549_spec.rb`.
  *Code:* `RemoveRedundantIndexForPgHero5549`.

- [x] **POSTGRESQL-PERSISTENCE-KNOWLEDGE-CHUNK-INDEXES-001** — Knowledge-chunk prefix cleanup SHALL verify
  both original full nonunique default-btree definitions and the valid full
  nonunique coverer on `(project_id, status, knowledge_artifact_id, sequence)`
  before concurrent removal. It SHALL preserve rows and unrelated indexes,
  recover partial removal, and verify every existing rollback target before
  restoring either missing prefix. Invalid restored targets SHALL be rejected.
  Tests SHALL own their schema and preserve the public catalog.
  *Tests:* `spec/migrations/remove_redundant_index_for_pg_hero5590_spec.rb`.
  *Code:* `RemoveRedundantIndexForPgHero5590`.

- [x] **POSTGRESQL-PERSISTENCE-OUTCOME-FEEDBACK-PROJECT-INDEX-001** — When
  removing the redundant `outcome_feedbacks` project index, the migration SHALL
  require the valid original nonunique full default-btree prefix on `project_id`
  and a valid full nonunique btree coverer on `(project_id, submitted_at)` before
  concurrent removal. It SHALL reject invalid or changed target or coverer
  definitions without mutation, restore or verify the original prefix on
  rollback, reject an incompatible or invalid existing rollback target, preserve
  rows and other indexes, and permit reapplication. Isolated-schema tests SHALL
  preserve the public catalog and verify that representative `project_id` lookup
  and `project_id`-ordered-by-`submitted_at` plans use the retained composite
  index after removal.
  *Issue:* #6414.
  *Tests:* `spec/migrations/remove_redundant_outcome_feedbacks_project_id_index_spec.rb`.
  *Code:* `RemoveRedundantOutcomeFeedbacksProjectIdIndex`.

- [x] **POSTGRESQL-PERSISTENCE-OUTCOME-FEEDBACK-HISTORY-INDEX-001** — When
  removing the redundant `outcome_feedback_histories` outcome-feedback index,
  the migration SHALL require the original nonunique full default-btree prefix
  and a valid full nonunique btree coverer on
  `(outcome_feedback_id, occurred_at)` before concurrent removal. It SHALL
  reject missing, partial, unique, differently keyed or invalid coverers and
  changed redundant-index definitions without mutation, restore the original
  prefix on rollback, reject an incompatible or invalid existing rollback
  target, preserve rows and other indexes, and permit reapplication.
  Isolated-schema tests SHALL preserve the public catalog and verify the
  retained lookup and ordered-history plans with representative selective data.
  *Tests:* `spec/migrations/remove_redundant_outcome_feedback_history_index_for_pg_hero6411_spec.rb`.
  *Code:* `RemoveRedundantOutcomeFeedbackHistoryIndexForPgHero6411`.

- [x] **POSTGRESQL-PERSISTENCE-AB-TEST-COHORT-INDEX-001** — When removing
  the redundant `ab_test_cohorts.ab_test_id` index, the migration SHALL require
  the original nonunique full default-btree prefix and a valid full unique btree
  coverer on `(ab_test_id, issue_id)` before concurrent removal. It SHALL retain
  the coverer and its uniqueness contract, preserve rows and unrelated indexes,
  restore the original prefix on rollback, reject incompatible target or coverer
  definitions without mutation, and permit reapplication. Isolated-schema tests
  SHALL preserve the public catalog and verify the retained `ab_test_id` lookup path.
  *Issue:* #6431.
  *Tests:* `spec/migrations/remove_redundant_ab_test_cohort_ab_test_id_index_spec.rb`.
  *Code:* `RemoveRedundantAbTestCohortAbTestIdIndex`.

- [x] **POSTGRESQL-PERSISTENCE-PR-IMPLEMENTATION-LINK-INDEX-001** — When removing
  the redundant `pull_request_implementation_links.pull_request_id` index, the
  migration SHALL require the original nonunique full default-btree prefix and
  a valid full unique btree coverer on `(pull_request_id, issue_id)` before
  concurrent removal. It SHALL retain the coverer and its uniqueness contract,
  preserve rows and unrelated indexes, restore the original prefix on rollback,
  reject incompatible target or coverer definitions without mutation, and
  permit reapplication. Isolated-schema tests SHALL preserve the public catalog
  and verify the retained `pull_request_id` lookup path.
  *Issue:* #6309.
  *Tests:* `spec/migrations/remove_redundant_pull_request_implementation_links_pull_request_id_index_spec.rb`.
  *Code:* `RemoveRedundantPullRequestImplementationLinksPullRequestIdIndex`.

- [x] **POSTGRESQL-PERSISTENCE-MODEL-BENCHMARK-INDEX-001** — When removing
  the redundant `model_benchmark_results.llm_model_id` index, the migration
  SHALL require the original nonunique full default-btree prefix, a valid full
  nonunique btree coverer on `(llm_model_id, evaluated_at)`, and a valid unique
  evidence-identity index before concurrent removal. It SHALL retain the
  coverer and the evidence-identity uniqueness contract, preserve rows and
  unrelated indexes, restore the original prefix on rollback, reject
  incompatible target, coverer, or evidence-identity definitions without
  mutation, and permit reapplication. Isolated-schema tests SHALL preserve the
  public catalog and verify the retained `llm_model_id` lookup path.
  *Issue:* #6583.
  *Tests:* `spec/migrations/remove_redundant_model_benchmark_results_llm_model_id_index_spec.rb`.
  *Code:* `RemoveRedundantModelBenchmarkResultsLlmModelIdIndex`.
