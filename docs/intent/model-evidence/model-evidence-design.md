---
parent: PAID
prefix: MODEL-EVIDENCE
---

# Low-Level Design: Model Price and Benchmark Evidence

> Companion to the high-level design (`docs/high-level-design.md`). Tracks
> GitHub issue #6561 (part of the #6559 price-sensitive selection epic,
> RDR-008 model-selection lineage). This segment is the evidence store the
> epic's later selector issues (#6563, #6565) will read from.

## Purpose

Automatic, price-sensitive model selection needs independently sourced
evidence for a particular model, route and reasoning effort. The existing
`LlmModel` catalog carries unversioned snapshot columns
(`input_cost_per_million`, `output_cost_per_million`,
`capability_score`), but no observation dates, sources, currencies,
conditions, expiry, cached-input pricing, or benchmark provenance. A catalog
row can say what a model costs today, but not when that was observed, by
whom, under what conditions, or what comparable coding evidence backs its
quality at a specific effort.

This segment adds three append-mostly evidence tables and read services on
top of the existing catalog — without changing live routing.

## Decisions

### Three tables, one evidence contract

- `llm_model_prices` — one row per (model, route, source, observation
  time). Columns: `route` (`openrouter` / `direct` / `subscription`),
  `billing_kind` (`api` / `free` / `subscription_quota` / `overage`),
  `currency`, `units`, `input_price`, `cached_input_price`, `output_price`
  (all nullable decimals in the row's `units`), `pricing_conditions` (jsonb,
  the published conditions the prices apply under), `source`,
  `observed_at`, `expires_at`, `operator_override`, and
  `retention_restriction`.
- `model_benchmark_results` — one row per (benchmark name, version,
  source, evaluated model, effort, observation time). Columns: `effort`,
  `test_conditions`, `score` (percentage on that benchmark), `evaluated_at`,
  `reviewed_by_id` / `reviewed_at` for reviewed imports.
- `llm_model_aliases` — dated alias→target rows: `alias_name`,
  `llm_model_id`, `source`, `effective_from`, `effective_to`.

Prices and benchmarks are versioned by observation time, not mutated in
place: a new observation appends a row. That is what makes a historical
as-of resolution reproducible after newer evidence arrives.

### Zero vs missing vs free vs quota vs overage

`nil` price components are *missing* (unknown); `0` is an *explicit observed
zero*. An `api`/`overage` row may carry every component missing: that is a
recorded observation of incomplete pricing (OpenRouter lists models without
usable prices), which the lookup reports as incomplete — never as zero and
never silently absent. `billing_kind: "free"` says the route charges nothing
at all (the zero comes from the route, not from reading a `nil` as zero).
Subscription routes use `subscription_quota` rows for included usage and
`overage` rows for potential beyond-quota rates; the lookup never values
subscription usage at an unrelated API rate.

### Reuse of the OpenRouter sync

`FreeModels::Sync` already fetches OpenRouter's full
`/api/v1/models` payload. `ModelEvidence::OpenRouterPriceSync` records price
observations from that same payload for models that already exist in the
catalog — free models get `billing_kind: "free"` rows with their observed
zero prices and `cache_read` conversions; paid models with a catalog row get
`billing_kind: "api"` rows. OpenRouter publishes provider-qualified ids
(`openai/gpt-5.6-terra`) while seeded catalog rows are keyed by the bare
model id, so a payload matches the catalog row stored under either form
(the same qualified/bare convention as `Runner#manual_direct_outbound_bare_model_id`).
Per-token USD prices are converted to per-million units. OpenRouter
`expiration_date` values become `expires_at`. Models not in the catalog get
no rows: creating catalog rows for every OpenRouter model would change live
routing, and this issue is forbidden from doing that.

Operator-pinned rows (`operator_override: true`) are protected on a
same-identity conflict — the conflict update's WHERE clause skips them —
and the lookup separately prefers the newest operator-pinned row over newer
scheduled-sync rows, so a pinned price stays selected after later syncs.
Conflict updates coalesce `retention_restriction`, and the sync carries the
model/route's newest observed `retention_restriction` forward onto newly
appended rows, so an operator-set restriction survives later syncs.

The append-only table is bounded: each sync prunes its own
`openrouter_sync` observations older than a 365-day retention window,
keeping the newest observation per (model, route, source) so a model's
last price evidence never disappears. Operator-pinned rows and rows from
other sources (operator, reviewed imports) are never pruned by the sync.

### Reviewed imports and the reproducible fixture

`ModelEvidence::Import` imports a JSON fixture: catalog rows (created
inertly when missing — `catalog_source: "sample"`, `active: false`), price,
benchmark, and alias rows. When a `reviewed_by` user is supplied, imported
benchmark rows are stamped `reviewed_by` / `reviewed_at`. Re-importing the
same fixture is idempotent (unique evidence identities), so the fixture is
reproducible: same file, same rows, same lookup fingerprints.

The fixture file is a trust boundary: a price entry may carry only the
known price keys, every price row is validated through `LlmModelPrice`
before the upsert, and a malformed fixture fails with the offending file
and model named instead of reaching the bulk insert.

The worked example from #6559 ships as dated sample data only
(`db/fixtures/model_evidence/worked-example-2026-12-27.json`, observed
2026-12-27, standard OpenRouter prices, Artificial Analysis Terminal-Bench
4.1). It is illustrative, not production defaults, and never touches
`Models::SeedKnownModels::KNOWN_MODELS`.

### Capability scores are not benchmark percentages

`LlmModel.capability_score` is a 0–10 generic heuristic. A benchmark
percentage is evidence on one named benchmark at one version and effort.
Nothing in this segment writes one into the other. The lookup reports both
separately; a conflicting benchmark *version* set is reported as a conflict
rather than silently resolved.

### Alias resolution and estimate invalidation

`ModelEvidence::ResolveAlias` resolves an alias to the target effective at
an as-of time (latest `effective_from <= as_of`, still open). The lookup
flags a stale alias when a later alias row that redirects the alias to a
different target exists after the as-of time, so a saved estimate cannot
keep using a target the alias no longer points at. A later row that keeps
the same target leaves the resolved evidence unchanged, so it is not
flagged.

`ModelEvidence::Fingerprint` digests the exact evidence behind a result:
resolved target, route, effort, and the identities (source + observation
time + rates / scores) of the price and benchmark rows used. Row ids are
deliberately excluded so a re-imported fixture reproduces the same
fingerprint, and so is the lookup's wall-clock as-of time: observation
times already live inside each row identity, so unchanged evidence keeps
a stable fingerprint across lookups at different times. When the alias
target, a rate, or the effort changes, the fingerprint changes, so any
estimate recorded against the old fingerprint is stale. Because evidence
rows are append-mostly and dated, resolving the same model and as-of again
reproduces the same rows and fingerprint.

### Bounded, tenant-safe lookup

`ModelEvidence::Lookup` is a read-only service for selection and display:

- bounded: one model (plus its alias target), its as-of rows per route, and
  its benchmark rows for the requested effort — no catalog scans;
- tenant-safe: database reads only. No HTTP, no client calls, no harness
  invocation, so it is safe to call inside admission/selection paths where
  external calls are forbidden (external I/O stays in the sync jobs);
- provider-specific behavior stays in `agent_harness`: the lookup accepts
  caller-provided `supported_efforts` (derived from the runner/harness
  contract); when supplied, that list takes precedence over the catalog's
  `reasoning_effort_values` declaration — the harness-derived contract is
  the authority and a disagreement with the catalog is not flagged. It
  never invents a provider enum.

Verification outcomes the lookup reports: alias redirects and changes,
unavailable / expired / incomplete prices, benchmark version conflicts,
unreviewed or stale benchmark imports, unsupported effort, and subscription
routes (quota + potential overage, never an API rate).

### What this is not

- **Not a live-routing change.** Nothing here feeds `Models::Select`, tier
  selection, or runner config. The sample rows are inactive.
- **Not cost estimation.** No token-mix math, retry math, or quota
  arithmetic — that is #6563's shadow evaluator. The lookup exposes the
  evidence rates and their completeness flags only; a missing component is
  never read as zero.
- **Not benchmark verification.** Paid does not run benchmarks; it records
  externally sourced, reviewed evidence with provenance.

## References

- `app/models/llm_model_price.rb`
- `app/models/model_benchmark_result.rb`
- `app/models/llm_model_alias.rb`
- `app/services/model_evidence/open_router_price_sync.rb`
- `app/services/model_evidence/import.rb`
- `app/services/model_evidence/resolve_alias.rb`
- `app/services/model_evidence/lookup.rb`
- `app/services/model_evidence/fingerprint.rb`
- `app/services/free_models/sync.rb` (integration point)
- `db/fixtures/model_evidence/worked-example-2026-12-27.json`
