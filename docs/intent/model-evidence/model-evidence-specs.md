# EARS Specs: Model Price and Benchmark Evidence

> Testable claims for versioned model prices, comparable coding benchmark
> evidence, alias resolution, and the bounded lookup (#6561, part of #6559).
> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r MODEL-EVIDENCE-001`).

## Versioned prices

- [x] **MODEL-EVIDENCE-001** — When a price observation is recorded, the
  system SHALL store one `LlmModelPrice` row per model, route, source, and
  observation time carrying source, observed time, currency, units, pricing
  conditions, and optional expiry, with input, cached input, and output
  prices as separate nullable components where `nil` means missing and `0`
  means an observed zero, and SHALL classify the row's billing kind as
  `api`, `free`, `subscription_quota`, or `overage`.
  *Code:* `LlmModelPrice`.

- [x] **MODEL-EVIDENCE-002** — When the existing OpenRouter free-model sync
  runs, the system SHALL record price observations from the same payload for
  models already present in the catalog (matching catalog rows stored under
  either the provider-qualified or the bare model id, converting per-token
  USD prices to per-million units, treating OpenRouter `expiration_date`
  values as row expiry, and recording observed free routes as
  `billing_kind: "free"`), SHALL NOT create catalog rows for OpenRouter
  models missing from the catalog, SHALL skip operator-overridden price
  rows on a same-identity conflict while evidence lookup prefers the newest
  operator-pinned row over newer scheduled observations, SHALL preserve an
  observed `retention_restriction` when a sync updates the same evidence
  identity or appends a newer observation, and SHALL bound its own
  observation history (pruning sync-sourced rows older than a retention
  window while keeping the newest observation per evidence identity and
  never pruning an operator-pinned row).
  *Code:* `ModelEvidence::OpenRouterPriceSync`, `FreeModels::Sync`,
  `ModelEvidence::PriceEvidence`.

## Comparable coding benchmark evidence

- [x] **MODEL-EVIDENCE-003** — When a coding benchmark result is recorded,
  the system SHALL store one `ModelBenchmarkResult` row carrying benchmark
  name, benchmark version, source, evaluated model, effort, test
  conditions, score, and evaluation date, SHALL constrain the score to the
  0–100 percentage range of that benchmark, and SHALL NOT write a benchmark
  score into `LlmModel.capability_score` or derive a benchmark percentage
  from a capability score.
  *Code:* `ModelBenchmarkResult`.

- [x] **MODEL-EVIDENCE-004** — When a reviewed import runs against a
  fixture, the system SHALL record the reviewing user and review time on
  imported benchmark rows, SHALL make repeated imports of the same fixture
  idempotent through unique evidence identities, and SHALL import the
  #6559 worked example fixture as dated sample data only.
  *Code:* `ModelEvidence::Import`,
  `db/fixtures/model_evidence/worked-example-2026-12-27.json`.

## Aliases and estimate invalidation

- [x] **MODEL-EVIDENCE-005** — When an alias is resolved, the system SHALL
  return the target model effective at the requested as-of time (the latest
  `effective_from` at or before it, whose effectiveness window is still
  open), and SHALL report an alias change when a later effective row exists
  that redirects the alias to a different target. A later row that keeps the
  same target changes no resolved evidence and SHALL NOT be reported as an
  alias change.
  *Code:* `ModelEvidence::ResolveAlias`, `LlmModelAlias`,
  `ModelEvidence::Lookup`.

- [x] **MODEL-EVIDENCE-006** — When model evidence is resolved, the system
  SHALL fingerprint the exact evidence used (resolved target, route,
  effort, and the identities of the price and benchmark rows), so that a
  change of alias target, observed rate, or effort produces a different
  fingerprint and any estimate recorded against the prior fingerprint is
  stale, while re-resolving the same model over unchanged evidence keeps
  reproducing the same fingerprint. The digest SHALL NOT include the
  lookup's wall-clock as-of time (observation times live in the row
  identities), so the fingerprint tracks the evidence rather than the
  clock.
  *Code:* `ModelEvidence::Fingerprint`, `ModelEvidence::Lookup`.

- [x] **MODEL-EVIDENCE-007** — When evidence is incomplete, incompatible,
  or expired, the system SHALL NOT treat it as zero-cost or as a
  supported-effort quality win: a missing price component SHALL be reported
  missing rather than assumed zero, an expired price SHALL be reported
  expired, and a benchmark score at an effort the model cannot accept SHALL
  be reported unsupported.
  *Code:* `ModelEvidence::Lookup`, `ModelEvidence::PriceEvidence`,
  `ModelEvidence::BenchmarkEvidence`.

## Bounded lookup

- [x] **MODEL-EVIDENCE-008** — When selection or display asks for model
  evidence, the system SHALL answer from a bounded, database-only lookup
  that resolves aliases, reports price availability per route
  (distinguishing unavailable, expired, and incomplete), reports benchmark
  version conflicts, unreviewed or stale benchmark imports, and unsupported
  effort, and on a subscription route SHALL report subscription quota and
  potential overage separately without valuing subscription usage at an
  API rate. The lookup SHALL make no external calls so admission paths stay
  free of network I/O, and provider-specific effort verification SHALL come
  from callers using the agent-harness contract.
  *Code:* `ModelEvidence::Lookup`.

- [x] **MODEL-EVIDENCE-009** — When sample data is imported from the worked
  example fixture, the system SHALL create catalog rows only for model ids
  missing from the catalog, marked `catalog_source: "sample"` and inactive,
  SHALL leave existing catalog rows and their routing fields untouched, and
  SHALL NOT add the sample models to the seeded known-models snapshot.
  *Code:* `ModelEvidence::Import`, `LlmModel`.
