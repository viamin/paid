# EARS Specs: Direct-Outbound Model Catalog Coverage

> Testable claims for seed catalog coverage of `Runner::DIRECT_OUTBOUND_API_PROVIDERS`
> and the openrouter/pareto-code row. Status markers: `[x]` implemented ·
> `[ ]` active gap · `[D]` deferred. Each ID is a grep target across specs,
> tests, and code (`grep -r DIRECT-OUTBOUND-CATALOG-001`).

## Coverage

- [x] **DIRECT-OUTBOUND-CATALOG-001** — When
  `Models::SeedKnownModels.call` runs, the system SHALL create or update at
  least one active `LlmModel` row per `service_type` declared in
  `Runner::DIRECT_OUTBOUND_API_PROVIDERS`.
- [x] **DIRECT-OUTBOUND-CATALOG-002** — When seeding runs more than once with
  unchanged inputs, the system SHALL leave every previously seeded row's
  attributes unchanged (idempotent upsert, no spurious `updated_at` touches).

## Pareto Row

- [x] **DIRECT-OUTBOUND-CATALOG-003** — When
  `Models::SeedKnownModels.call` seeds the `openrouter/pareto-code` row, the
  system SHALL set `provider: "openrouter"`, `catalog_source: "seeded"`, and
  `pricing_tier: "paid"`.
- [x] **DIRECT-OUTBOUND-CATALOG-004** — When `FreeModels::Sync` runs, the
  system SHALL NOT deactivate or otherwise modify the `openrouter/pareto-code`
  row, because it is scoped to `catalog_source: "seeded"`, outside
  `LlmModel.openrouter_synced_free`.

## Degradation Contract

- [x] **DIRECT-OUTBOUND-CATALOG-005** — When a caller requests dropdown
  options for a direct-outbound provider with no active catalog rows, the
  system SHALL return an empty relation from `LlmModel.dropdown_options_for`
  so the caller can render `LlmModel::CUSTOM_MODEL_OPTION` alone instead of an
  empty select.

## Provider-Derived Runner Setup

- [x] **DIRECT-OUTBOUND-CATALOG-006** — When the runner form renders an
  API-key direct-outbound runner (`opencode`, `kilocode`, `pi`, `omp`), the
  system SHALL derive the effective provider from the selected API key's
  `api_service_type` instead of rendering a second `api_provider` form control.
- [x] **DIRECT-OUTBOUND-CATALOG-007** — When the selected API key changes for
  an API-key direct-outbound runner, the system SHALL refresh the model
  dropdown to the catalog rows for that key's `api_service_type`.
- [x] **DIRECT-OUTBOUND-CATALOG-008** — When a new or updated API-key
  direct-outbound runner is saved, the system SHALL stop persisting
  `config[runner_key]["api_provider"]`; legacy stored values remain a fallback
  only for pre-existing rows that have not yet been rewritten.
- [x] **DIRECT-OUTBOUND-CATALOG-009** — When the runner form renders the model
  dropdown for an existing API-key direct-outbound runner whose configured
  model is outside the active catalog for its derived provider (deactivated
  or manually entered), the system SHALL still render that model as a
  selectable, pre-selected option, so saving an unrelated field never
  silently clears or invalidates it.
- [x] **DIRECT-OUTBOUND-CATALOG-010** — When the derived provider for an
  API-key direct-outbound runner has no active catalog rows and no currently
  configured model to preserve, the runner form SHALL render a manual
  model-id text field instead of a permanently disabled, empty select.

- [x] **DIRECT-OUTBOUND-CATALOG-011** — When an API-key direct-outbound
  runner is saved, catalog-provider validation SHALL accept an exact
  OpenRouter-synced model row for an OpenRouter key even when its provider is
  the upstream vendor. Other keys SHALL still require their own provider;
  manual foreign-vendor rows SHALL NOT receive this exception. Saving SHALL
  preserve the existing catalog identity and vendor.
  *Tests:* `spec/models/runner_openrouter_synced_catalog_spec.rb`.

## Retired Providers

- [x] **DIRECT-OUTBOUND-CATALOG-012** — When an owner creates or changes an
  API key, a runner or the welcome-chat key, the system SHALL NOT offer a
  service type listed in `RunnerProviderCatalog::RETIRED_API_SERVICE_TYPES`
  and SHALL refuse one submitted through a form, API or MCP tool with the
  retirement reason. A stored retired key SHALL remain renameable and
  deletable, and SHALL move to a supported provider only with a new secret.
  A stored retired runner SHALL remain deletable without removing its
  historical runs or usage records.
  *Tests:* `spec/models/provider_api_key_spec.rb`,
  `spec/models/runner_spec.rb`, `spec/requests/provider_api_keys_spec.rb`,
  `spec/requests/runners_spec.rb`, `spec/system/onboarding_chat_api_key_spec.rb`.
- [x] **DIRECT-OUTBOUND-CATALOG-013** — When a runner whose credential or
  key-less legacy provider names a retired service type would build an agent,
  free-policy or chat request, the system SHALL raise a configuration error
  carrying the owner notice and SHALL NOT send the credential to any other
  provider endpoint.
  *Tests:* `spec/models/runner_spec.rb`,
  `spec/services/chat_sessions/build_llm_client_spec.rb`.
- [x] **DIRECT-OUTBOUND-CATALOG-014** — While a runner targets a retired
  service type, the system SHALL exclude it from agent-run selection,
  fallback, rate-limit fallback, chat fallback and LLM-request routing, and
  SHALL show the owner notice on the runner and API key pages.
  *Tests:* `spec/models/runner_spec.rb`,
  `spec/services/agent_runs/runner_resolver_spec.rb`,
  `spec/models/user_setting_llm_routing_spec.rb`,
  `spec/requests/runners_spec.rb`, `spec/requests/provider_api_keys_spec.rb`,
  `spec/system/retired_inception_provider_spec.rb`.
- [x] **DIRECT-OUTBOUND-CATALOG-015** — When `Models::SeedKnownModels.call`
  runs, the system SHALL NOT seed a model for a retired provider and SHALL
  deactivate, not delete, a previously seeded one.
  *Tests:* `spec/services/models/seed_known_models_spec.rb`.
