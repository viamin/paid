---
parent: PAID
prefix: KNOWLEDGE
---

# Low-Level Design: Knowledge Base

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment backfills the shipped knowledge-base, semantic-search, redaction, and
> knowledge-evolution behavior described across RDR-018, RDR-021, and RDR-027.

## Purpose

Paid now ships the knowledge system that earlier brownfield docs still
described as planned:

- PostgreSQL as the canonical store for project versions, collector runs,
  artifacts, chunks, links, and audit events
- Qdrant as a derived vector index for semantic retrieval
- PostgreSQL trigram and `tsvector` search for exact and lexical retrieval
- hybrid search and context-bundle assembly for prompt building
- redaction before embedding plus retroactive scrub/re-embed workflows
- per-run usage attribution and opt-in knowledge-evolution recommendations

This segment captures the intentional implementation so future work traces to
the system that actually shipped.

## Shipped Behavior

GoodJob knowledge collection for one project commit runs one registered
collector per continuation. Initial requests are limited to one unfinished
chain per project commit and skip when a continuation is already pending;
continuation jobs can enqueue despite that limit and share an execution key with
legacy full collection. A queued batch stops when its branch has advanced to a
newer commit, allowing the current commit's chain to use the knowledge worker.
Collector registration is published as one complete replacement during Rails
reload preparation, so a concurrently running targeted batch cannot observe a
partially rebuilt registry.
The import-time enqueue job and collector execution retry transient worktree
and PostgreSQL connection failures with bounded backoff; they report the
failure only when that retry policy is exhausted. Terminal failure marking at
exhaustion is best-effort: if the project lookup still cannot reach the
database, the skipped status write is logged and the original collection error
is still notified and re-raised. Each collector releases its container before the
next starts; Ruby heap memory remains subject to garbage collection. The
collector execution job also retries a Docker failure while provisioning or
seeding its isolated collector container with the same bounded backoff,
retaining the project's collecting status until the retry policy is exhausted.
tree-sitter and symbol-index collectors scan at most 25 source files per
continuation. Their stable relative-path cursor is persisted on the unique
collector run for a project version and collector type only after that shard's
artifacts are stored, so retries resume idempotently even if job arguments are
lost. Each shard streams artifacts to the store instead of accumulating the
repository's matches or artifacts in Puma. A paged parser timeout, unexpected
exit status, or malformed output fails the collector and retains its last
persisted checkpoint; it cannot authorize stale-artifact finalization. The
exact ast-grep no-matches status remains a valid empty shard. The churn-hotspot
collector pages the same way: it recomputes its repo-wide revision/complexity
ranking each continuation but only stores at most 500 ranked files per
perform, resuming from the last-stored file as cursor, since storing an
unbounded one-artifact-per-file ranking for a large repository — not the
ranking computation itself — was what could exceed the job's perform_timeout.
A collector run completes only after its final page; direct full collection
retains its existing single-call behavior. The final continuation checks every collector's
persisted status before marking older artifacts stale and the project ready;
skipped collectors that preserve existing artifacts remain exempt from staling.
Artifact identity serialization uses PostgreSQL transaction-scoped advisory
locks, so a collector interruption cannot leave a lock attached to a pooled
database session after its persistence transaction ends. Direct collector-runner
calls used by Temporal retain their existing contract.

### Knowledge credential selection

Embeddings resolve the effective owner's saved embedding credential binding
before documented platform fallback. A bound credential must match the
embedding transport and cannot silently change when another key is added.

Decision drafting uses the owning user's configured chat runners through
`Llm::Request`, including subscription runners. Credentials belong to the
selected Runner record, and managed subscriptions require an isolated execution
environment. Unrelated host keys never change the chosen authentication mode.
No vendor is a mandatory drafting dependency. The shared routing contract is
specified in [application LLM routing](../llm-routing/llm-routing-design.md).

### Dashboard runner readiness

The account dashboard retains Embedding and Decision Drafting runner health, but
does not treat the absence of a `RunnerState` as evidence that a runner can
execute. `Knowledge::RunnerReadiness` resolves local configuration only: a
supported embedding transport is `ready` when its applicable owner API key or
documented platform fallback is configured. Decision drafting reports the
selected Runner's API-key or subscription configuration. Missing credentials
and unsupported transports remain visible. Readiness never contacts the
provider and is not a live authentication validation.

Embedding candidate selection uses the same readiness result before runtime
configuration materializes a key, so the dashboard and runtime agree on the
safe credential-source metadata without turning a dashboard render into a
provider probe.

Dashboard aggregation follows `Project#effective_owner`, not the account
fallback owner. Each configured runner row identifies its effective owner and
project count, preventing one owner's credentials or circuit state from being
presented as account-wide. Configuration readiness and operational health
(rate-limit, circuit, and failure state) remain distinct. The short-lived
readiness cache versions projects, owner settings, credentials, and runner
states so ownership and credential changes are visible without a provider call.
Projects without a resolvable effective owner are omitted from runner-health
rows and counts because no owner's configuration can be reported truthfully.
On a cache miss, its aggregation loads those owner-scoped records in batches,
rather than querying once for every effective owner.

### Knowledge settings and credentials

User Settings exposes primary and fallback runners independently for embeddings
and application text, including decision drafting. Text selection accepts a
specific owned chat-enabled Runner, so multiple credentials or upstream
providers behind the same CLI remain distinguishable. Existing runner-key
preferences match configured records; they do not install or authorize a vendor.
Projects use their effective owner's settings. API credentials live on the
selected runner; subscriptions use their configured execution authentication.

Embedding endpoints must serve the configured model and dimensions. Changing
either on a populated knowledge base requires re-embedding. Embedding API-key
bindings and documented platform fallback remain separate from text routing.
Interactive chat retains its API transport requirement. Readiness exposes only
safe configuration metadata and never validates credentials with a provider.

### Canonical knowledge storage

Collector runs are versioned by project commit and write artifact/chunk/link
state into PostgreSQL. Full collection runs stale older active artifacts so the
knowledge base tracks what was known for each commit while still surfacing the
latest active view. Artifact identity updates use a non-blocking PostgreSQL
advisory lock: contention raises a retryable failure promptly instead of
consuming the collection job's wall-clock budget. `RunCollectorsJob` retries
that transient failure with its bounded backoff policy, preserving the
project's `collecting` status while it waits. On exhaustion it marks the
collection failed, reports the terminal exception, and re-raises it so the
adapter records the failed execution. This preserves serialized replacement
without allowing a stranded database lock to create a job timeout.

Full collection runs execute the registered collectors serially, and a large
repository can legitimately require more than the individual command timeouts
alone imply. `RunCollectorsJob` therefore has a 45-minute wall-clock ceiling:
long enough to finish a complete bounded collection while still terminating a
genuinely stuck container, git, network, or database operation.

Before container provisioning, the containerized collection path performs a
shallow host-side fetch of the pinned commit. Private repositories use the
project's GitHub credential in a repository-scoped HTTP header passed only
to the fetch process. The temporary checkout and its archive contain a clean
origin URL. A public repository can still use an anonymous fetch.
That fetch has its own five-minute
budget: long enough for a large repository or a transiently slow GitHub transfer
without consuming the full collection ceiling, while still failing as a
`CloneError` and removing its temporary checkout when the budget is exceeded.
`RunCollectorsJob` treats host-side clone staging failures as transient
infrastructure work: its
bounded retry policy retains the project's `collecting` status while retries
remain, then marks the collection failed and reports the terminal failure after
the retry budget is exhausted.
Rejected clone inputs raise `InvalidCloneError`, which skips the retry policy
and fails the collection on the first attempt. A failed host-side Git command
raises `CloneError` with its complete invocation, exit status, and available
command output so operators can diagnose a failure that uses the bounded retry
policy.

A host-side Git command that exceeds its budget is terminated rather than left
running, because a thread-level timeout alone strands a live `git` process
inside the temporary checkout the runner then removes (#6518). The timeout
raises a distinct `CloneTimeoutError` naming the invocation and the budget, and
is classified like the other transient collection failures (lock contention,
provisioning, database connectivity): `RunCollectorsJob` retries it with its
bounded backoff policy while the project keeps its `collecting` status, then
marks the collection failed, reports the terminal exception, and re-raises it
once that policy is exhausted. A one-off network stall during the fetch
therefore recovers on retry instead of immediately failing the project.

Each collector container is owned by a bounded lease on the persisted run of
its first requested (or, for a full collection, first registered) collector, a
row the collector runner itself transitions. When setup fails before that
collector starts, the still-pending run is marked failed so the staleness
detector re-collects the commit instead of treating it as in flight. Docker
labels carry the collector-run id, opaque lease token, and backend identifier;
the orphan janitor verifies all three under the collector-run lock.
The runner renews the lease before container work and releases it through normal
cleanup. Replacing an expired lease preserves its prior identity until the
container bearing that identity has been removed, so a retry cannot make an
abandoned predecessor unverifiable. A running container is recoverable only
when its matching lease has expired. Mismatched ownership, and any running
container without a resolvable owner, is retained with an actionable structured
warning, never inferred abandoned from its age, tail process, or Docker state.
A stopped container without a resolvable owner (created before lease labels,
or whose run was destroyed with its project) has no lease to verify and is
removed once older than the collector stale window. Workspace-volume retention
remains governed by the existing collector-volume lifecycle and is not
broadened by the container sweep. A
lease-blocked provisioning retry waits long enough for the bounded lease to
expire before its retry policy can report terminal collection failure.

Collector workspace setup seals source files as root-owned and read-only. It
grants owner write permission to Rails `log/` and `tmp/` while root still owns
them, then transfers those paths to the agent. This avoids requiring a
non-owner chmod after the ownership handoff; ordinary collector execution
retains its dropped capabilities and cannot change source permissions.

After a collector container is provisioned, Docker failures while streaming the
host clone into the workspace volume and while performing workspace setup are
classified as provisioning failures (`ProvisionError`) rather than the base
container error. Workspace setup errors retain the failed action and underlying
Docker error. This includes trusted setup inspection exhausting its deadline
before the workspace command starts; the expired command is not executed. The
collector jobs' bounded retry policy therefore covers transient failures before
terminal failure marking. A missing host `tar` executable raises
`Errno::ENOENT`, which remains the terminal base container error. This makes
failures diagnosable without logging repository contents or environment values.

### Derived vector indexing

Embeddings are generated for active chunks that still need vectors, then synced
into Qdrant using the chunk UUID as the point ID. Qdrant is intentionally a
derived index: vector payloads exclude chunk content, and semantic retrieval can
be rebuilt from PostgreSQL plus a re-embedding pass.

The embedding model and its vector dimensions are user-configurable per
`user_settings` (`kb_embedding_model`, `kb_embedding_dimensions`); the legacy
`text-embedding-3-large` / 3072 pair is the bundled default so existing
knowledge bases keep working. The `Knowledge::Embeddings::ProxyGenerator` reads
the configured values from the project's owner settings and threads them through
the secrets-proxy-backed container, which already accepted arbitrary provider /
model / dimensions via env vars. The runner-selection warning that fires when
multiple embedding runners are configured references the configured model and
dimensions rather than a hardcoded constant. Changing the model or dimensions
on a populated knowledge base invalidates the Qdrant index and requires a
re-embed; the embedding pipeline still records the new model id on each chunk
as it is re-embedded.

Embedding requests use the public `AgentHarness.embed` contract in both the
control-plane and isolated-container paths. The request-local credentials,
proxy endpoint, provider-routing header, model, dimensions, timeout, and
four-attempt bound are passed through unchanged. Agent Harness owns the one
bounded transport retry loop, including `Retry-After` and transient-error
classification. It returns batch vectors in input order and provider-reported
batch usage; Paid may retain its existing aggregate estimate for operational
accounting, but must not represent an equal per-vector allocation as a
provider measurement. Transport replacement alone preserves stored vectors and
requires neither a Qdrant schema change nor a re-embed.

### OKF bundle indexing

Projects that already maintain an OKF-style bundle — repo-local Markdown
files with YAML frontmatter under a conventional `.okf/` root or an
explicitly configured path (`options[:okf_paths]`) — get that bundle
indexed as curated knowledge. The optional collector (`okf` collector
type) skips cleanly when no bundle is present, so repositories without
OKF bundles are unaffected. Adopting OKF is never required.

Each valid concept file becomes a distinct curated artifact type
(`okf_concept`) so curated bundle knowledge stays separate from derived
collector output. Artifact metadata carries the source path, concept
type, title, tags, and last-commit metadata for the file; the Markdown
body is preserved verbatim as the artifact content and as curated
definition chunks.

Invalid bundle files (malformed frontmatter YAML, non-mapping
frontmatter, missing frontmatter, empty body, oversized files) are
recorded as findings in the collector run metadata rather than failing
the collector run, and every other collector is unaffected. Valid files
in the same bundle are still indexed.

Context-bundle assembly includes active `okf_concept` artifacts under an
explicit "Curated Knowledge (OKF bundle)" section.

### Curated knowledge lane

Some knowledge is durable, human/agent-authored context that explains why the
system works a certain way rather than derived collector output: business
context, imported documents, decision records, change intents, and OKF
concepts. `KnowledgeArtifact::CURATED_ARTIFACT_TYPES` is the single canonical
list of these curated artifact types; `KnowledgeArtifact.curated_type?` and
`KnowledgeArtifact#curated?` classify any artifact type against it, and the
`curated` / `derived` scopes filter by it. `Knowledge::Okf::Export` reuses the
same constant rather than duplicating the list.

This curated/derived distinction is surfaced everywhere knowledge is
consumed or reported on, without a separate storage backend or new artifact
schema — Postgres/Qdrant remain the runtime retrieval engine:

- **Search** — `Knowledge::Search` tags every result with `curated: true/false`
  so callers (the search UI, API consumers) can distinguish curated hits from
  derived ones without a second lookup.
- **Browse** — the knowledge browse index groups artifact-type tiles into a
  "Curated Knowledge" section and a "Derived Knowledge" section; the
  per-type browse page badges the type as Curated or Derived.
- **Knowledge map** — `Knowledge::Map::Build` includes `lane_counts`, an
  active/stale artifact-count breakdown by lane, alongside the existing
  per-type `artifact_counts`.
- **Usage stats** — `Knowledge::UsageStats#usage_by_lane` and
  `Knowledge::DashboardStats#usage_by_lane` bucket existing
  `knowledge_usage_stats` rows (already keyed by `artifact_type`) into
  curated/derived totals rather than requiring a new usage-tracking column.
  The account dashboard reuses one aggregate grouped by artifact type and goal
  for all three usage summaries, avoiding repeated scans without caching usage.
- **Context bundles** — `Knowledge::ContextBundle::Build::SECTION_ORDER`
  places every curated section (business context, imported documents, OKF,
  decisions, change intents) before every derived section (routes, symbols,
  schema, hotspots, stats), so curated knowledge is never pushed out of a
  token-constrained bundle by codebase-derived context. Within the decisions
  and change-intents sections, each record renders as a `####` block carrying
  its substance (decisions: summary, decision, consequences; change intents:
  intent, constraints, decisions made) rather than a title-only bullet, so
  the record is actionable in the prompt and contradictions between active
  records are visible (#3797).

### OKF bundle export

Paid remains the canonical knowledge store; OKF export (`Knowledge::Okf::Export`)
is an opt-in diagnostic and portability path, not a sync target. A project
member picks curated-only (`okf_concept`, `business_context`,
`reference_document`, `decision_record`, `change_intent`) or additional
derived artifact types (routes, symbols, schema, and similar collector
output), and the service renders each selected active artifact as Markdown
with YAML frontmatter, packaged as a downloadable `.tar.gz`
(`Knowledge::Okf::BundleArchive`, stdlib-only, no new gem dependency).

Frontmatter carries a `paid` block with the artifact's Paid knowledge-base
URI, artifact type, collector type, scope, identifier, source commit SHA,
and timestamps, so an exported file always traces back to the originating
Paid KB record. Body content is taken only from the artifact's active
chunks (preferring a `definition` chunk); artifacts with no active chunks —
i.e. fully redacted — are skipped rather than falling back to raw,
unscrubbed content. `Knowledge::Okf::Frontmatter` is shared between the OKF
collector (parse) and the exporter (render), so every exported file
round-trips through the same parser the collector uses to ingest a bundle.

### Decision record reconciliation

Decision records are drafted directly as `active` (no human review gate —
unlike `ChangeIntent`), so without retirement the corpus accumulates
monotonically. Supersession is therefore produced automatically at draft
time (#3797): `Knowledge::Decisions::Draft` shows the project's existing
active/draft decision records (bounded to the 20 most recent, id + title +
decision) to the drafting LLM and asks it to return `supersedes_ids` for any
existing record the new decision directly replaces. Judging replacement is
semantic, so it belongs to the LLM (ZFC); retiring the referenced records is
mechanical, so it stays in code (`Knowledge::Decisions::Supersede`: status
`superseded`, `superseded_by`, `reverts` link). References resolve only
against active/draft records in the same project; unresolvable or invalid
references are logged and skipped so a hallucinated id cannot fail an
otherwise successful draft.

### Search and retrieval

Exact retrieval uses PostgreSQL identifier matching with trigram fallback.
Semantic retrieval combines PostgreSQL lexical chunk search with Qdrant vector
search when an embedding provider and healthy Qdrant collection are available.
Hybrid search merges both result sets and reranks them with version, activity,
and link signals. Each retrieval path applies its requested limit to a
deterministically ordered chunk relation before loading chunk content or its
artifact/version metadata. Link signals come from SQL counts, never from
materializing a chunk's incoming or outgoing link records, so a matching
artifact with many chunks or links cannot expand a bounded search response.

When the vector half of semantic/hybrid search doesn't run to completion —
Qdrant unconfigured or unhealthy, the project has no chunks with an
`embedding_model` recorded yet, the Qdrant collection is missing or empty
(`no_index`, which catches the post-`rebuild_schema!` case where PostgreSQL
chunks still carry an `embedding_model` but the collection was recreated
without re-upserting points), query-embedding generation fails, or the
Qdrant call itself errors — `Knowledge::Search` reports that in `meta`
(`vector_search_status`, `degraded: true`) instead of silently returning
lexical-only results that look identical to a healthy hybrid search. A query
that legitimately has zero vector matches is not degraded; only a vector
search that could not run or complete is.

### Prompt context and attribution

Prompt-building flows use two retrieval surfaces:

- `Knowledge::ContextBundle::Build` for curated, token-budgeted context
- `Knowledge::Search` for direct search results

When an `agent_run_id` is provided, both surfaces record per-artifact-type
usage in `knowledge_usage_stats`, which powers downstream effectiveness and
evolution analysis.

### Redaction and re-embedding

Chunks are scanned for sensitive content before embedding. Fully redacted chunks
are marked `redacted` and excluded from embedding; partially redacted chunks are
cleaned and remain searchable. For already-indexed data, retroactive scrub and
re-embed workflows update PostgreSQL content and Qdrant state without losing
the surrounding knowledge graph.

### Progressive-disclosure knowledge map

`Knowledge::Map::Build` gives agents and humans a compact orientation view of
a project's knowledge base before they run search: active/stale artifact
counts by type, top scope directories, per-collector freshness (latest run
status against the most recently indexed commit), business-context and
imported-document presence, and inferred collector coverage gaps (never run,
failed, or stale). Output is bounded (top-N scopes/documents, no chunk
bodies) so it stays cheap to fetch repeatedly. It is exposed as a
user-authenticated API endpoint, a container-authenticated proxy endpoint for
agent tool use, and a section on the human knowledge browse page. It does not
change `Knowledge::Search` or `Knowledge::ContextBundle::Build` behavior.

### Knowledge evolution

Projects can opt into knowledge evolution. The workflow samples
`enhance_issue` outcomes, combines them with usage stats, asks an LLM for gap
analysis, and persists pending `KnowledgeRecommendation` records while
dismissing no-longer-flagged pending recommendations.

### Stable knowledge URIs

Every active `KnowledgeArtifact`/`KnowledgeChunk` exposes a canonical
`paidkb://` URI (`Knowledge::Uri`, `#knowledge_uri` on both models) instead of
relying on database ids as the citable handle:

```
paidkb://project/<project_id>/artifact/<artifact_type>/<scope>/<identifier>
paidkb://project/<project_id>/chunk/<chunk_uuid>
paidkb://project/<project_id>/commit/<sha>/artifact/<artifact_type>/<scope>/<identifier>
```

`<scope>` and `<identifier>` are percent-encoded; a blank scope_path or
identifier encodes as an empty path segment rather than a sentinel string.
Decode preserves the empty string so an artifact stored with `scope_path: ""`
or `identifier: ""` still resolves through its URI; nil is normalized to `""`
on round-trip because the grammar has no way to distinguish the two. The
`commit/<sha>` segment adds a
version-pinned handle (`KnowledgeArtifact#versioned_knowledge_uri`) that
resolves against the artifact's project version even after it goes stale,
without changing the active-view grammar.

`Knowledge::Uri::Resolver` resolves a URI back to its record, scoped to a
project the caller has already authorized elsewhere (Pundit); it raises
`ProjectMismatchError` rather than resolve across a project boundary embedded
in the URI. `Api::KnowledgeSearchController#resolve`
(`GET /api/knowledge/resolve?uri=...`) exposes this for future agent/MCP
tools.

URIs are threaded into: hybrid/exact/semantic search results (`uri`,
`artifact_uri`), knowledge browse/artifact views, `Knowledge::ContextBundle::Build`'s
`citations` output, and `KnowledgeAuditEvent#details[:uri]` for
chunk-targeted audit events (auto-attached in `Knowledge::Provenance::AuditLog`
since a chunk URI needs only the project id and chunk id already present on
every event's target).

### Knowledge lint and drift checks

`Knowledge::Quality::Lint` adds a read-only "knowledge lint" pass adapted from
OKF validate/lint. It runs a fixed set of `Knowledge::Quality::Checks::*`
checks against a project's artifacts, chunks, links, and usage telemetry and
returns a bounded list of structured findings. Each finding carries a stable
`code` (e.g. `stale_scope_path`, `orphaned_chunk`, `low_usage_type`,
`chunk_missing_embedding`), a severity (`info`, `warning`, `error`), a
`target_type`/`target_id` for traceability, and a short `detail` string.
`embedding_coverage_critical` escalates `chunk_missing_embedding` from a
per-chunk `warning` into a single project-level `error` finding once
embedding coverage across active chunks is at or near zero, so a project
where semantic search has structurally stopped contributing doesn't just
read as one more warning among thousands of identical ones.
The service is read-only — no `Knowledge*` model is mutated — and does not
change `Knowledge::CollectorRunner`, `Knowledge::Search`, or
`Knowledge::ContextBundle::Build` behavior. The report is exposed through a
JSON API endpoint (matching the existing `/api/knowledge/*` namespace) for
agents and CI consumers and through a human-readable project page section so
operators can review findings without writing a script.

## Important Boundaries

- **Not MeiliSearch.** The superseded RDR-018 sketch referenced MeiliSearch for
  full-text search. The shipped implementation uses PostgreSQL trigram and
  `tsvector` search instead, with Qdrant only for vector retrieval.
- **Not Qdrant-as-source-of-truth.** PostgreSQL remains canonical; Qdrant is a
  rebuildable derivative.
- **Not automatic collector mutation.** Knowledge-evolution analysis produces
  pending recommendations for human review; it does not silently add or remove
  collectors.
- **Project id in the URI is not a new leak.** `Project` has no external UUID;
  its bigint id is already exposed in every project URL
  (`/projects/:id`, `/projects/:id/knowledge/...`), so embedding it in a
  knowledge URI doesn't expose anything that wasn't already public within the
  app's own authorization boundary. Artifact/chunk database ids stay internal
  — the URI carries the artifact's natural identifier instead.
