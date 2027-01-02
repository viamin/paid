# EARS Specs: Knowledge Base

> Testable claims for shipped knowledge collection, retrieval, redaction, and
> evolution behavior. Status markers: `[x]` implemented · `[ ]` active gap ·
> `[D]` deferred. Each ID is a grep target across specs, tests, and code
> (`grep -r KNOWLEDGE-001`).

- [x] **KNOWLEDGE-001** — When Paid collects project knowledge for a commit, the
  system SHALL persist versioned collector output in PostgreSQL as project
  versions, collector runs, artifacts, chunks, and links, and SHALL stale older
  active artifacts after a full successful collection run for a newer commit.
  When concurrent collection contends for an artifact identity, it SHALL not
  wait indefinitely on a database advisory lock; it SHALL fail the collection
  attempt promptly and retry through the job's bounded retry policy. During
  artifact persistence, it SHALL use a transaction-scoped advisory lock so an
  interrupted collector cannot retain that lock through a pooled database
  session after its transaction ends. During those retryable attempts, it SHALL
  retain the project's `collecting` status;
  after the retry policy is exhausted, it SHALL mark the collection failed and
  report the terminal failure through the job exception-notification path.
  A full collection job SHALL retain a 45-minute wall-clock ceiling so a large,
  complete collection can finish while a genuinely stuck operation still
  terminates and reports its failure.
  *Code:* `app/services/knowledge/collector_runner.rb`,
  `app/services/knowledge/artifact_store.rb`, `app/jobs/run_collectors_job.rb`.
  *Test:* `spec/services/knowledge/collector_runner_spec.rb`,
  `spec/services/knowledge/artifact_store_spec.rb`,
  `spec/jobs/run_collectors_job_spec.rb`.

- [x] **KNOWLEDGE-018** — When Rails reloads the knowledge collector
  configuration while collection jobs may run, it SHALL publish the complete
  collector registry atomically so a targeted registered collector is never
  rejected because registration is only partially complete.
  *Code:* `app/services/knowledge/collector_runner.rb`,
  `config/initializers/knowledge_collectors.rb`.
  *Test:* `spec/services/knowledge/collector_runner_spec.rb`.

- [x] **KNOWLEDGE-020** — When the project has a GitHub credential, the
  containerized collector SHALL authenticate the pinned host fetch with that
  credential. The credential SHALL stay out of the Git arguments, checkout,
  container, and diagnostics. A project without a credential SHALL retain
  anonymous fetch behavior. Failure diagnostics SHALL redact the credential
  used by that fetch even if a later lookup would return a different token.
  *Code:* `app/services/knowledge/containerized_runner.rb`.
  *Test:* `spec/services/knowledge/containerized_runner_spec.rb`.

- [x] **KNOWLEDGE-016** — When the containerized knowledge collector fetches a
  pinned repository commit on the host, it SHALL allow the shallow fetch up to
  five minutes before failing as a `CloneError`, and SHALL remove the temporary
  host checkout on failure. A host-side Git command that exceeds its budget
  SHALL terminate the Git process group rather than leave a live `git` process
  running inside the removed checkout, and SHALL raise a distinct
  `CloneTimeoutError` identifying the Git invocation and the elapsed budget.
  It SHALL retry host-side clone staging failures, including `CloneTimeoutError`,
  through the collector job's bounded retry policy, retaining the project's
  `collecting` status while a retry remains; after exhaustion, it SHALL mark the
  collection failed and report the terminal failure through the
  exception-notification path. Rejected clone inputs SHALL raise an
  `InvalidCloneError` that skips the retry policy and fails the collection on
  the first attempt.
  *Code:* `app/services/knowledge/containerized_runner.rb`,
  `app/jobs/run_collectors_job.rb`, `app/jobs/run_collector_batch_job.rb`.
  *Test:* `spec/services/knowledge/containerized_runner_spec.rb`,
  `spec/jobs/run_collectors_job_spec.rb`,
  `spec/jobs/run_collector_batch_job_spec.rb`.

- [x] **KNOWLEDGE-018** — When a host-side Git command for a containerized
  knowledge collection exits unsuccessfully, the collector SHALL raise a
  `CloneError` that identifies the complete Git invocation, exit status, and
  available command output, or explicitly states that no output was produced.
  That failure SHALL use the collector job's bounded retry policy.
  *Code:* `app/services/knowledge/containerized_runner.rb`.
  *Test:* `spec/services/knowledge/containerized_runner_spec.rb`.

- [x] **KNOWLEDGE-019** — When a containerized knowledge collector is created,
  it SHALL carry an exact, backend-bound, bounded lease to the persisted run of
  a collector it executes. When container setup fails before that collector
  starts, its run SHALL be marked failed rather than left pending. The orphan
  cleanup path SHALL remove a running
  collector only while holding that owner record's lock and only after its
  matching lease expires. When a retry replaces an expired lease before cleanup,
  the prior lease identity SHALL remain persisted until its labeled container is
  removed. A valid lease SHALL preserve a running command;
  mismatched ownership, or a running container without a resolvable owner,
  SHALL be retained and logged for an operator rather than inferred from age,
  output, or Docker state. A stopped collector container without a resolvable
  owner SHALL be removed once older than the collector stale window. Collector
  workspace volumes remain subject to their existing lifecycle retention path.
  When a retry is blocked by a still-valid collector lease, the collector job
  SHALL remain retryable long enough for that bounded lease to expire before it
  can report terminal collection failure.
  *Code:* `app/models/collector_run.rb`,
  `app/services/knowledge/containerized_runner.rb`,
  `app/jobs/docker_orphan_cleanup_job.rb`, `app/jobs/run_collectors_job.rb`.
  *Test:* `spec/models/collector_run_spec.rb`,
  `spec/services/knowledge/containerized_runner_spec.rb`,
  `spec/jobs/docker_orphan_cleanup_job_spec.rb`,
  `spec/jobs/run_collectors_job_spec.rb`.

- [x] **KNOWLEDGE-017** — When Docker fails while provisioning an isolated
  knowledge collector container or while seeding its isolated workspace
  (repository archive streaming, trusted setup inspection deadline exhaustion,
  or root-owned setup commands), the collector
  SHALL classify the failure as a provisioning failure and retry it through
  the bounded collector-job retry policy, retaining the project's
  `collecting` status while a retry remains. After that policy is exhausted,
  it SHALL mark the collection failed and report the terminal failure through
  the exception-notification path. When the
  host `tar` executable is missing, the collector SHALL raise the base container
  error without retry.
  *Code:* `app/services/knowledge/containerized_runner.rb`,
  `app/jobs/run_collectors_job.rb`, `app/jobs/run_collector_batch_job.rb`.
  *Test:* `spec/services/knowledge/containerized_runner_spec.rb`,
  `spec/jobs/run_collectors_job_spec.rb`,
  `spec/jobs/run_collector_batch_job_spec.rb`.

- [x] **KNOWLEDGE-018** — When isolated collector workspace setup fails, the
  runner SHALL report both the failed setup action and the underlying Docker
  error message, so operators can distinguish container infrastructure failures
  from repository filesystem failures. A Docker exec failure during workspace
  setup SHALL be classified as a provisioning failure rather than the base
  container error, so the bounded collector-job retry policy retries transient
  setup failures before terminal failure marking.
  Before transferring Rails `log/` and `tmp/` to the agent, workspace setup
  SHALL grant their owner write permission while they remain root-owned,
  keeping the rest of the source tree root-owned and read-only.
  *Code:* `app/services/knowledge/containerized_runner.rb`,
  `app/jobs/run_collectors_job.rb`, `app/jobs/run_collector_batch_job.rb`.
  *Test:* `spec/services/knowledge/containerized_runner_spec.rb`,
  `spec/jobs/run_collectors_job_spec.rb`.

- [x] **KNOWLEDGE-015** — When import-time knowledge collection or collector
  execution encounters a transient PostgreSQL connection failure, it SHALL
  retry through its bounded job retry policy, retain the project's
  `collecting` status while a retry remains, and defer exception notification
  until that policy is exhausted. When that policy is exhausted while the
  database connection is still unavailable, terminal status marking SHALL be
  skipped and logged without suppressing notification or re-raising of the
  original collection error.
  *Code:* `app/jobs/enqueue_knowledge_collection_job.rb`,
  `app/jobs/run_collectors_job.rb`.
  *Test:* `spec/jobs/enqueue_knowledge_collection_job_spec.rb`,
  `spec/jobs/run_collectors_job_spec.rb`.

- [x] **KNOWLEDGE-014** — When GoodJob collects knowledge for a project commit,
  each perform SHALL execute at most one collector type and enqueue the next
  type only after success. After all types complete or skip, the chain SHALL
  verify persisted collector statuses before staling older artifacts and
  marking the project ready. If a perform is interrupted while a collector is
  marked running, its retry SHALL replay idempotent artifact writes and finish
  the collector without reviving explicitly deleted artifacts. A batch
  collector SHALL serialize with a legacy full collector job for the same
  project commit, and its continuation SHALL enqueue even when initial
  collection requests occupy their enqueue slots. A batch for a commit no
  longer at the target branch head SHALL skip collection. The tree-sitter and
  symbol-index collectors SHALL process a bounded page of source files per
  perform, persist a stable relative-path cursor only after the shard's
  artifacts are stored, and resume idempotently from that cursor until all
  files are covered. They SHALL stream bounded shard artifacts to persistence
  without materializing repository-wide matches or artifact arrays. Unexpected
  parser errors, timeouts, and malformed parser output SHALL fail a paged
  collector without advancing its checkpoint or permitting finalization. Only
  the exact no-matches exit status SHALL count as an empty successful shard.
  The churn-hotspot collector SHALL likewise process a bounded page of its
  ranked file list per perform, recomputing the ranking each page and
  resuming from the last-stored file as cursor, so storing a large
  repository's churn artifacts cannot alone exceed the job's perform_timeout.
  *Code:* `app/jobs/run_collector_batch_job.rb`,
  `app/jobs/run_collector_continuation_job.rb`,
  `app/services/knowledge/collector_runner.rb`,
  `app/services/knowledge/artifact_store.rb`,
  `app/services/knowledge/collectors/concerns/ast_grep_runner.rb`,
  `app/services/knowledge/collectors/churn_hotspot_collector.rb`.
  *Test:* `spec/jobs/run_collector_batch_job_spec.rb`,
  `spec/services/knowledge/collector_runner_spec.rb`,
  `spec/services/knowledge/artifact_store_spec.rb`,
  `spec/services/knowledge/collector_runner_shard_failures_spec.rb`,
  `spec/services/knowledge/collectors/concerns/ast_grep_runner_spec.rb`,
  `spec/services/knowledge/collectors/churn_hotspot_collector_spec.rb`.

- [x] **KNOWLEDGE-CREDENTIAL-001** — When a knowledge owner selects a saved
  credential for embeddings, Paid SHALL persist a binding
  to that existing credential, resolve it ahead of platform fallback in direct
  embedding, and expose only safe
  owner/service/source/status metadata. An incompatible binding, including one
  configured on a runner without a supported API transport, SHALL fail with
  actionable configuration status rather than fall through to ambient CLI
  credentials; adding another key SHALL not change a bound operation, and a
  bound key SHALL not be deletable until replaced or unbound.
  *Code:* `app/services/knowledge/credential_selection.rb`,
  `app/services/knowledge/runner_configuration.rb`,
  `app/services/knowledge/analysis_runner.rb`,
  `app/controllers/api/secrets_proxy_controller.rb`,
  `app/services/knowledge/decisions/draft.rb`.
  *Test:* `spec/services/knowledge/runner_configuration_spec.rb`,
  `spec/services/knowledge/analysis_runner_spec.rb`,
  `spec/services/knowledge/decisions/draft_spec.rb`,
  `spec/requests/api/secrets_proxy_spec.rb`.

- [x] **KNOWLEDGE-002** — When active chunks need embeddings, the system SHALL
  redact them before embedding, SHALL skip fully redacted chunks, and SHALL
  sync derived vectors into Qdrant without storing chunk content in the Qdrant
  payload.
  *Code:* `app/services/knowledge/embeddings/pipeline.rb`,
  `app/services/knowledge/qdrant/point_sync.rb`.
  *Test:* `spec/services/knowledge/embeddings/pipeline_spec.rb`.

- [x] **KNOWLEDGE-003** — When a project performs knowledge search, the system
  SHALL support exact retrieval through PostgreSQL identifier/trigram matching,
  semantic retrieval through PostgreSQL lexical search plus Qdrant vector
  search when available, and hybrid retrieval that merges and reranks both
  result sets. Each retrieval path SHALL apply the requested limit to its
  deterministic chunk ordering before materializing chunk content, artifact
  metadata, or link associations, and SHALL obtain link-ranking counts through
  SQL aggregation rather than loading link records.
  *Code:* `app/services/knowledge/search.rb`,
  `app/services/knowledge/search/exact.rb`,
  `app/services/knowledge/search/semantic.rb`,
  `app/services/knowledge/search/hybrid.rb`,
  `app/services/knowledge/search/reranker.rb`.
  *Test:* `spec/services/knowledge/search_spec.rb`.

- [x] **KNOWLEDGE-011** — When knowledge search executes in `semantic` or
  `hybrid` mode, the system SHALL report in `meta` whether the vector-search
  half of retrieval ran to completion (`vector_search_status: "ok"`) or
  contributed nothing because it was skipped or failed (`not_configured`,
  `unhealthy`, `no_embeddings`, `no_index`, `embedding_failed`, or `error`),
  SHALL set `degraded: true` whenever the status is not `"ok"`, SHALL check
  project-wide embedding coverage before spending an embedding-generation
  call, so a project with zero embedded chunks short-circuits to
  `no_embeddings` instead of querying an embedding provider on every search,
  and SHALL verify the Qdrant collection actually contains vectors
  (not just that PostgreSQL chunks have an `embedding_model`) so a project
  whose index was dropped, never populated, or recreated by
  `rebuild_schema!` without re-upserting points short-circuits to `no_index`
  rather than silently returning zero vector hits that look identical to a
  healthy search. Exact-mode search, which never runs vector search, reports
  `vector_search_status: "not_applicable"` and `degraded: false`. This lets
  callers distinguish "no matches for this query" (status `ok`, zero hits)
  from "no vector index available for this project" (any other status),
  instead of both looking identical to a healthy hybrid search.
  *Code:* `app/services/knowledge/search.rb`,
  `app/services/knowledge/search/semantic.rb`,
  `app/services/knowledge/search/hybrid.rb`.
  *Test:* `spec/services/knowledge/search_spec.rb`,
  `spec/services/knowledge/search/semantic_spec.rb`,
  `spec/services/knowledge/search/hybrid_spec.rb`.

- [x] **KNOWLEDGE-004** — When Paid builds a knowledge context bundle for a
  prompt, the system SHALL assemble prioritized knowledge sections within a
  token budget from active project knowledge and durable decision artifacts.
  *Code:* `app/services/knowledge/context_bundle/build.rb`.
  *Test:* `spec/services/knowledge/context_bundle/build_spec.rb`.

- [x] **KNOWLEDGE-005** — When knowledge search or context-bundle assembly is
  performed with an `agent_run_id`, the system SHALL attribute consumed
  knowledge by artifact type and context channel to that run so later analysis
  can aggregate usage and effectiveness.
  *Code:* `app/services/knowledge/search.rb`,
  `app/services/knowledge/context_bundle/build.rb`,
  `app/services/prompts/build_for_issue.rb`,
  `app/temporal/activities/analyze_issue_activity.rb`,
  `app/temporal/activities/enhance_issue_activity.rb`,
  `app/services/knowledge/usage_stats.rb`.
  *Test:* `spec/services/knowledge/search_spec.rb`,
  `spec/services/knowledge/context_bundle/build_spec.rb`,
  `spec/services/knowledge/usage_stats_spec.rb`,
  `spec/temporal/activities/analyze_issue_activity_spec.rb`.

- [x] **KNOWLEDGE-006** — When operators retroactively scrub already-indexed
  knowledge, the system SHALL update PostgreSQL chunk content and status, SHALL
  delete affected Qdrant points, and SHALL record audit events for the scrub.
  *Code:* `app/services/knowledge/redaction/scrubber.rb`.
  *Test:* `spec/services/knowledge/redaction/scrubber_spec.rb`.

- [x] **KNOWLEDGE-007** — When active chunks were partially redacted after they
  were previously embedded, the system SHALL support re-embedding the scrubbed
  content into Qdrant and SHALL record the re-embedded audit trail.
  *Code:* `app/services/knowledge/redaction/reembed.rb`.
  *Test:* `spec/services/knowledge/redaction/reembed_spec.rb`.

- [x] **KNOWLEDGE-008** — When knowledge evolution is enabled for a project,
  the system SHALL sample enhance-issue outcomes and usage data, analyze
  knowledge gaps, and persist pending recommendation records while dismissing
  stale pending recommendations that are no longer flagged.
  *Code:* `app/jobs/knowledge_evolution_job.rb`,
  `app/temporal/workflows/knowledge_evolution_workflow.rb`,
  `app/temporal/activities/record_knowledge_recommendations_activity.rb`.
  *Test:* `spec/temporal/workflows/knowledge_evolution_workflow_spec.rb`,
  `spec/temporal/activities/record_knowledge_recommendations_activity_spec.rb`.

- [x] **KNOWLEDGE-OKF-001** — When Paid collects knowledge for a repository
  that contains no OKF bundle, the OKF collector SHALL skip without producing
  artifacts and SHALL leave other collectors and the overall collection status
  unaffected.
  *Code:* `app/services/knowledge/collectors/okf_collector.rb`,
  `config/initializers/knowledge_collectors.rb`.
  *Test:* `spec/services/knowledge/collectors/okf_collector_spec.rb`.

- [x] **KNOWLEDGE-OKF-002** — When a repository contains an OKF bundle at a
  conventional `.okf/` root or an explicitly configured path, the OKF collector
  SHALL index each valid Markdown concept file with YAML frontmatter as a
  searchable curated artifact of the distinct `okf_concept` type whose metadata
  carries source path, concept type, title, tags, and last-commit metadata, and
  SHALL preserve the Markdown body as the artifact content and as curated
  definition chunks.
  *Code:* `app/services/knowledge/collectors/okf_collector.rb`.
  *Test:* `spec/services/knowledge/collectors/okf_collector_spec.rb`.

- [x] **KNOWLEDGE-OKF-003** — When a knowledge context bundle is assembled for
  a project with active `okf_concept` artifacts, the system SHALL include that
  curated knowledge under an explicit OKF section within the token budget.
  *Code:* `app/services/knowledge/context_bundle/build.rb`.
  *Test:* `spec/services/knowledge/context_bundle/build_spec.rb`.

- [x] **KNOWLEDGE-OKF-004** — When an OKF bundle file is invalid (missing or
  malformed frontmatter, non-mapping frontmatter, empty body, or oversized
  file), the OKF collector SHALL record a finding in the collector run
  metadata, SHALL complete the run, and SHALL still index the valid files in
  the same bundle.
  *Code:* `app/services/knowledge/collectors/okf_collector.rb`.
  *Test:* `spec/services/knowledge/collectors/okf_collector_spec.rb`.

- [x] **KNOWLEDGE-009** — When an agent or human requests a project's
  knowledge map, the system SHALL return a bounded summary of active/stale
  artifact counts by type, top scope directories, per-collector freshness
  (latest run status and commit), business-context and imported-document
  presence, and inferred collector coverage gaps (never run, failed, or
  stale relative to the latest indexed commit), without including chunk
  bodies, and SHALL leave existing search and context-bundle behavior
  unchanged.
  *Code:* `app/services/knowledge/map/build.rb`,
  `app/controllers/api/knowledge_map_controller.rb`,
  `app/controllers/api/proxy/knowledge_map_controller.rb`,
  `app/controllers/knowledge/browse_controller.rb`.
  *Test:* `spec/services/knowledge/map/build_spec.rb`,
  `spec/requests/api/knowledge_map_spec.rb`,
  `spec/requests/api/proxy/knowledge_map_spec.rb`.

- [x] **KNOWLEDGE-OKF-005** — When a project member exports selected active
  knowledge artifacts as an OKF bundle, the system SHALL render each selected
  artifact as Markdown with YAML frontmatter carrying its artifact type,
  collector type, scope, identifier, source commit SHA, timestamps, and a
  Paid knowledge-base URI; SHALL exclude artifacts with no active
  (non-redacted, non-stale) chunk content; SHALL let the caller choose
  curated-only or additional derived artifact types; and SHALL package the
  result as a downloadable archive whose files round-trip through the same
  frontmatter parser the OKF collector uses to ingest bundles. The export is
  opt-in and does not alter project knowledge state or imply OKF adoption.
  *Code:* `app/services/knowledge/okf/export.rb`,
  `app/services/knowledge/okf/frontmatter.rb`,
  `app/services/knowledge/okf/bundle_archive.rb`,
  `app/controllers/projects/okf_exports_controller.rb`.
  *Test:* `spec/services/knowledge/okf/export_spec.rb`,
  `spec/services/knowledge/okf/frontmatter_spec.rb`,
  `spec/services/knowledge/okf/bundle_archive_spec.rb`,
  `spec/requests/projects/okf_exports_spec.rb`.

- [x] **KNOWLEDGE-CURATED-001** — Paid SHALL maintain a single canonical list
  of curated artifact types (durable, human/agent-authored knowledge —
  business context, imported documents, decision records, change intents, OKF
  concepts) distinct from derived collector output, and every consumer that
  needs to classify an artifact type as curated or derived SHALL reference
  that canonical list rather than duplicating it.
  *Code:* `app/models/knowledge_artifact.rb`,
  `app/services/knowledge/okf/export.rb`.
  *Test:* `spec/models/knowledge_artifact_spec.rb`.

- [x] **KNOWLEDGE-CURATED-002** — When knowledge search returns results, the
  system SHALL tag each result with whether its artifact type is curated so
  callers can distinguish curated knowledge from derived knowledge without a
  second lookup.
  *Code:* `app/services/knowledge/search.rb`.
  *Test:* `spec/services/knowledge/search_spec.rb`.

- [x] **KNOWLEDGE-CURATED-003** — When a project member browses knowledge,
  the system SHALL present curated artifact types separately from derived
  artifact types in the browse index and SHALL label an artifact type's
  browse page as curated or derived.
  *Code:* `app/controllers/knowledge/browse_controller.rb`,
  `app/views/knowledge/browse/index.html.erb`,
  `app/views/knowledge/browse/show.html.erb`.
  *Test:* `spec/requests/knowledge/browse_spec.rb`.

- [x] **KNOWLEDGE-CURATED-004** — When Paid assembles a knowledge context
  bundle within a token budget, the system SHALL order curated sections
  (business context, imported documents, OKF, decisions, change intents)
  before derived sections (routes, symbols, schema, hotspots, stats) so
  curated knowledge is not displaced by codebase-derived context under
  budget pressure.
  *Code:* `app/services/knowledge/context_bundle/build.rb`.
  *Test:* `spec/services/knowledge/context_bundle/build_spec.rb`.

- [x] **KNOWLEDGE-CURATED-005** — When usage stats are aggregated for a
  project or account, the system SHALL report curated-knowledge usage
  separately from derived-artifact usage, bucketed from the existing
  per-artifact-type usage records.
  *Code:* `app/services/knowledge/usage_stats.rb`,
  `app/services/knowledge/dashboard_stats.rb`,
  `app/views/dashboard/_knowledge_widget.html.erb`.
  *Test:* `spec/services/knowledge/usage_stats_spec.rb`,
  `spec/services/knowledge/dashboard_stats_spec.rb`,
  `spec/views/dashboard/knowledge_widget_partial_spec.rb`.

- [x] **KNOWLEDGE-CURATED-006** — When the knowledge map is built for a
  project, the system SHALL include an active/stale artifact-count breakdown
  by curated/derived lane alongside the existing per-type artifact counts.
  *Code:* `app/services/knowledge/map/build.rb`.
  *Test:* `spec/services/knowledge/map/build_spec.rb`.

- [x] **KNOWLEDGE-EMBED-001** — When a user configures a knowledge base, the
  system SHALL let them pick any embedding model id served by the configured
  embedding runner together with the dimensions the model emits, validate
  the model id (non-blank, bounded length) and dimensions (positive integer
  bounded by a sensible ceiling), and SHALL use those values when the
  embedding pipeline generates or re-embeds chunks. Defaults preserve the
  legacy `text-embedding-3-large` / 3072 pair so existing knowledge bases
  continue to work without a re-embed. The runner-selection log line that
  warns about embedding fallback SHALL reference the configured model and
  dimensions rather than a hardcoded constant.
  *Code:* `app/models/user_setting.rb`,
  `app/services/knowledge/embeddings/generate.rb`,
  `app/services/knowledge/embeddings/proxy_generator.rb`,
  `app/services/knowledge/runner_selector.rb`,
  `app/services/knowledge/provider_selector.rb`,
  `app/controllers/user_settings_controller.rb`,
  `app/views/user_settings/edit.html.erb`,
  `db/migrate/20260808071316_add_kb_embedding_model_to_user_settings.rb`.
  *Test:* `spec/models/user_setting_spec.rb`,
  `spec/services/knowledge/embeddings/generate_spec.rb`,
  `spec/services/knowledge/embeddings/proxy_generator_spec.rb`,
  `spec/services/knowledge/runner_selector_spec.rb`,
  `spec/services/knowledge/provider_selector_spec.rb`.

- [x] **KNOWLEDGE-EMBED-002** — When Paid generates a knowledge embedding
  batch on either the host or an isolated embedding container, it SHALL call
  public `AgentHarness.embed` with the secrets-proxy endpoint, explicit
  credentials, provider-routing header, configured model, dimensions, timeout,
  and a four-attempt request bound. Agent Harness SHALL remain the sole owner
  of request retries, including `Retry-After` and transient/auth error
  classification. Returned vectors SHALL remain in provider input order and
  compatible with stored vectors; provider-reported batch usage SHALL remain
  aggregate (or unknown), never an allocated per-vector provider measurement.
  Replacing this transport SHALL NOT require a schema migration or re-embed.
  *Code:* `app/services/knowledge/embeddings/generate.rb`,
  `app/services/knowledge/embedding_runner.rb`.
  *Test:* `spec/services/knowledge/embeddings/generate_spec.rb`,
  `spec/services/knowledge/embedding_runner_spec.rb`.

- [x] **KNOWLEDGE-URI-001** — When Paid generates a handle for an active
  knowledge artifact or chunk, the system SHALL build a canonical
  `paidkb://project/<project_id>/...` URI using percent-encoded scope/
  identifier segments, and SHALL additionally support a version-pinned
  variant that inserts a `commit/<sha>` segment without changing the
  active-view grammar. Parsing an arbitrary string back into a URI SHALL
  raise `Knowledge::Uri::InvalidUriError` for anything that isn't a
  well-formed `paidkb://` URI.
  *Code:* `app/services/knowledge/uri.rb`, `app/models/knowledge_artifact.rb`,
  `app/models/knowledge_chunk.rb`.
  *Test:* `spec/services/knowledge/uri_spec.rb`.

- [x] **KNOWLEDGE-URI-002** — When Paid resolves a knowledge URI, the system
  SHALL look up the referenced chunk or artifact (active-view, or pinned to
  the project version matching a `commit/<sha>` segment) scoped to the
  project the caller already authorized, and SHALL raise
  `Knowledge::Uri::Resolver::ProjectMismatchError` rather than resolve when
  the URI's embedded project id does not match that project.
  *Code:* `app/services/knowledge/uri/resolver.rb`,
  `app/controllers/api/knowledge_search_controller.rb`.
  *Test:* `spec/services/knowledge/uri/resolver_spec.rb`,
  `spec/requests/api/knowledge_search_spec.rb`.

- [x] **KNOWLEDGE-URI-003** — When Paid returns knowledge search results,
  renders knowledge browse/artifact views, builds a context bundle, or
  records a chunk-targeted knowledge audit event, the system SHALL include
  the stable knowledge URI for the cited chunk/artifact alongside its
  existing database-id fields.
  *Code:* `app/services/knowledge/search/exact.rb`,
  `app/services/knowledge/search/semantic.rb`,
  `app/services/knowledge/context_bundle/build.rb`,
  `app/services/knowledge/provenance/audit_log.rb`,
  `app/views/knowledge/search/_results.html.erb`,
  `app/views/knowledge/browse/show.html.erb`,
  `app/views/knowledge/artifacts/show.html.erb`.
  *Test:* `spec/services/knowledge/search/exact_spec.rb`,
  `spec/services/knowledge/search/semantic_spec.rb`,
  `spec/services/knowledge/context_bundle/build_spec.rb`,
  `spec/services/knowledge/provenance/audit_log_spec.rb`.

- [x] **KNOWLEDGE-LINT-001** — When a project requests a knowledge quality
  report, the system SHALL run read-only lint/drift checks against the
  project's artifacts, chunks, links, and usage telemetry, SHALL return a
  bounded list of structured findings with stable severity levels (info,
  warning, error) and evidence (target type/id, scope, artifact type, and a
  short detail string), SHALL classify each finding with a stable `code` so
  callers can filter and aggregate, SHALL NOT mutate any knowledge state, and
  SHALL leave existing collection, search, context-bundle, and redaction
  behavior unchanged. The checks overlap the existing knowledge map (`Knowledge::Map::Build`)
  by surfacing the same stale-collector and coverage-gap signals as structured
  findings, plus: stale file-path scope_paths, stale commit SHA references,
  empty or fully-redacted artifact bodies, missing embeddings on active chunks,
  chunks without a redaction scan, low-usage artifact types, and links whose
  endpoints no longer resolve. Each check SHALL contribute at most
  `MAX_FINDINGS_PER_CHECK` findings to the report; a check that exceeds the cap
  SHALL be listed in a `truncated_checks` field with its omitted count so the
  "bounded" guarantee holds even for projects with tens of thousands of
  matches. The `stale_scope_path` check SHALL determine file existence by
  listing the repository's HEAD tree once per report and checking membership
  in-memory, rather than spawning a git subprocess per artifact.
  *Code:* `app/services/knowledge/quality/lint.rb`,
  `app/services/knowledge/quality/checks/*.rb`,
  `app/controllers/api/knowledge_quality_controller.rb`,
  `app/controllers/knowledge/quality_controller.rb`,
  `app/views/knowledge/quality/show.html.erb`.
  *Test:* `spec/services/knowledge/quality/lint_spec.rb`,
  `spec/services/knowledge/quality/checks/*_spec.rb`,
  `spec/requests/api/knowledge_quality_controller_spec.rb`,
  `spec/requests/knowledge/quality_spec.rb`.

- [x] **KNOWLEDGE-LINT-002** — When a project has at least
  `EmbeddingCoverageCritical::MIN_ACTIVE_CHUNKS` active chunks and the
  fraction with an `embedding_model` recorded is at or below
  `EmbeddingCoverageCritical::NEAR_ZERO_THRESHOLD`, the knowledge lint report
  SHALL contribute a single project-level `embedding_coverage_critical`
  finding at `error` severity, distinct from and in addition to the
  per-chunk `chunk_missing_embedding` `warning` findings, so an operator or
  automated check scanning findings by severity does not have to notice that
  every one of up to `MAX_FINDINGS_PER_CHECK` identical warnings is the same
  underlying problem.
  *Code:* `app/services/knowledge/quality/checks/embedding_coverage_critical.rb`,
  `app/services/knowledge/quality/lint.rb`.
  *Test:* `spec/services/knowledge/quality/checks/embedding_coverage_critical_spec.rb`.

- [x] **KNOWLEDGE-CONTAINER-001** — When Paid runs a containerized LLM call
  for embedding generation or decision drafting (`Knowledge::AnalysisRunner`),
  the container SHALL be attached to the restricted `paid_agent` Docker
  network (creating it first if missing) rather than Docker's unrelated
  default `bridge` network, because the secrets proxy is only reachable by
  its `paid-proxy` DNS alias on `paid_agent` (RDR-054). A container on any
  other network cannot resolve or reach the proxy, so every `call_llm`
  attempt fails before a provider is ever contacted. Network setup failures
  SHALL raise `Knowledge::AnalysisRunner::ContainerError` rather than
  propagating a raw `NetworkPolicy::Error`.
  *Code:* `app/services/knowledge/analysis_runner.rb`.
  *Test:* `spec/services/knowledge/analysis_runner_spec.rb`.

- [x] **KNOWLEDGE-CONTAINER-002** — When Paid stages input for a containerized
  embedding call (`Knowledge::EmbeddingRunner`), it SHALL transfer the input
  by streaming a tar archive into the container over the Docker API socket
  rather than bind-mounting a host directory created by the current process,
  because that directory is not visible to the Docker daemon in DooD
  deployments (the daemon runs outside this process's container), which
  silently mounts an empty directory and fails every embedding call reading
  `/paid-input/texts.json`.
  *Code:* `app/services/knowledge/embedding_runner.rb`.
  *Test:* `spec/services/knowledge/embedding_runner_spec.rb`.

- [x] **KNOWLEDGE-010** — When decision-record drafting (`Knowledge::Decisions::Draft`)
  cannot produce a `DecisionRecord` because the LLM output was unparseable,
  missing required fields, or record creation failed, the system SHALL treat
  the run as a failure — distinct from a legitimate skip caused by a blank
  change summary — and `Activities::DraftDecisionRecordActivity` SHALL report
  `success: false` and mark the `draft_decision_record` `AgentRunPhase` as
  `failed`, so pipeline health observability cannot silently report a failing
  drafting path as `completed` (#3795). A legitimate skip SHALL still report
  `success: true` with a `completed` phase. Best-effort semantics are
  preserved: the failure is logged and does not propagate past the activity,
  so the agent execution workflow is not broken.
  *Code:* `app/services/knowledge/decisions/draft.rb`,
  `app/temporal/activities/draft_decision_record_activity.rb`.
  *Test:* `spec/services/knowledge/decisions/draft_spec.rb`,
  `spec/temporal/activities/draft_decision_record_activity_spec.rb`.

- [x] **KNOWLEDGE-011** — When a `KnowledgeRun` fails, the system SHALL persist
  a structured `failure_reason` (one of `KnowledgeRun::FAILURE_REASONS`),
  the terminating error's `error_class` and `error_message` when one was
  raised, and a `completed_at` stamp so the run can be aggregated by reason
  and time without log archaeology (#3796). Per-attempt outcomes SHALL be
  recorded on each entry in `provider_attempts` (`outcome`, `error_class`,
  `error_message`) so a failed run is no longer a row of timestamps with
  only `final_provider = nil` to distinguish it from a successful one.
  Callers that already compute a `reason:` (`Knowledge::Decisions::Draft`,
  `Knowledge::Embeddings::ProxyGenerator`, the provider/runner executors)
  SHALL route that reason into the persisted record rather than only
  logging it. Decision drafting SHALL record each configured runner attempt
  and its final outcome through the shared application LLM routing path.
  *Code:* `app/models/knowledge_run.rb`,
  `app/services/knowledge/decisions/draft.rb`,
  `app/services/knowledge/embeddings/proxy_generator.rb`,
  `app/services/knowledge/runner_executor.rb`,
  `db/migrate/20260903010526_add_failure_reason_to_knowledge_runs.rb`.
  *Test:* `spec/models/knowledge_run_spec.rb`,
  `spec/services/knowledge/decisions/draft_spec.rb`,
  `spec/services/knowledge/embeddings/proxy_generator_spec.rb`,
  `spec/services/knowledge/runner_executor_spec.rb`,
  `spec/services/knowledge/provider_executor_spec.rb`.

- [x] **KNOWLEDGE-012** — When decision-record drafting (`Knowledge::Decisions::Draft`)
  runs for a project that already has active or draft decision records, the
  drafting prompt SHALL present those existing records (id, title, decision,
  bounded to the most recent 20) so the drafting LLM can judge whether the
  new record replaces any of them, and when the LLM returns `supersedes_ids`,
  the system SHALL retire each referenced record through
  `Knowledge::Decisions::Supersede` (status `superseded`, `superseded_by`
  set, `reverts` link recorded) rather than letting contradictory records
  accumulate. References SHALL resolve only against active/draft records in
  the same project; unresolvable or invalid references SHALL be logged and
  skipped without failing the draft (#3797).
  *Code:* `app/services/knowledge/decisions/draft.rb`,
  `app/services/knowledge/decisions/supersede.rb`,
  `db/seeds/prompts.rb`.
  *Test:* `spec/services/knowledge/decisions/draft_spec.rb`,
  `spec/services/knowledge/decisions/supersede_spec.rb`.

- [x] **KNOWLEDGE-013** — When a knowledge context bundle includes decision
  records or change intent records, each rendered record SHALL carry its
  substance — decisions: summary, decision, and consequences; change
  intents: intent, constraints, and decisions made — rather than a title
  alone, within the existing token budget, so a consuming agent can act on
  the records and notice contradictions between active records instead of
  seeing a recency-ordered title list (#3797).
  *Code:* `app/services/knowledge/context_bundle/build.rb`.
  *Test:* `spec/services/knowledge/context_bundle/build_spec.rb`.

- [x] **KNOWLEDGE-DASHBOARD-003** — When the account knowledge dashboard
  calculates usage by artifact type, goal and lane, it SHALL reuse one grouped
  usage aggregate while preserving account isolation and exact totals.
  *Test:* `spec/services/knowledge/dashboard_stats_spec.rb`.

- [x] **KNOWLEDGE-DASHBOARD-001** — When the Dashboard renders Knowledge
  Runner Health, it SHALL retain both Embedding and Decision Drafting sections
  and report configuration readiness separately from operational health. A
  runner without a configured applicable credential SHALL be
  `missing_credential`, a runner unsupported by its operation transport SHALL
  be `unsupported_transport`, and a configured credential that the relevant
  execution path materializes SHALL be `ready`; the status SHALL expose only
  its safe source/service metadata and SHALL state that it is not upstream
  authentication validation. Rendering SHALL not make a provider call or
  expose a secret.
  *Code:* `app/services/knowledge/runner_readiness.rb`,
  `app/services/knowledge/dashboard_stats.rb`,
  `app/views/dashboard/_knowledge_widget.html.erb`.
  *Test:* `spec/services/knowledge/dashboard_stats_spec.rb`,
  `spec/views/dashboard/knowledge_widget_partial_spec.rb`.

- [x] **KNOWLEDGE-SETTINGS-001** — When a user edits knowledge settings, the
  system SHALL expose primary and ordered fallback runners for embedding and
  decision drafting, display each configured runner's local safe readiness
  metadata (API service, selected key name/source, missing credential, or
  unsupported transport), and link to API-key management without exposing a
  secret or contacting a provider. The selected owner key SHALL match runtime
  resolution, project settings SHALL apply through each project's effective
  owner including fallback ownership, and the form SHALL explain platform and
  CLI subscription billing/authentication boundaries. Embedding fallbacks SHALL
  be documented as requiring a compatible configured model and dimensions;
  changing either for populated knowledge requires re-embedding.
  *Code:* `app/controllers/user_settings_controller.rb`,
  `app/models/user_setting.rb`, `app/services/knowledge/settings_readiness.rb`,
  `app/services/knowledge/runner_readiness.rb`,
  `app/views/user_settings/edit.html.erb`.
  *Test:* `spec/requests/user_settings_spec.rb`,
  `spec/services/knowledge/settings_readiness_spec.rb`.

- [x] **KNOWLEDGE-DASHBOARD-002** — When account-level Knowledge Runner
  Health is computed, it SHALL aggregate configured runners by every
  project's `effective_owner`, identify each row's owner scope and project
  count, and version its bounded cache from project ownership, fallback-owner
  account membership state, owner settings, credentials, and runner state
  changes. It SHALL not present the account
  fallback owner's readiness as valid for another project's owner. On a cache
  miss, it SHALL batch-load the owners' settings, runner states, and API keys
  rather than issuing owner-level queries. Projects without a resolvable
  effective owner SHALL be omitted from runner-health rows and counts.
  *Code:* `app/services/knowledge/dashboard_stats.rb`.
  *Test:* `spec/services/knowledge/dashboard_stats_spec.rb`.
