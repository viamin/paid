# EARS Specs: Model Selection

> Testable claims for run-level model choice and its audit trail.
> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.

- [x] **MODEL-SELECTION-001** — When a compatible model selection succeeds, the
  system SHALL persist one `ModelSelection` per run with selector metadata,
  ranked candidates, final tier, and any escalation details, and SHALL emit the
  corresponding decision log.
  *Code:* `Models::Select`.

- [x] **MODEL-SELECTION-002** — When meta-agent selection is used, the system
  SHALL choose only from the tier- and provider-compatible candidate pool and
  SHALL route the LLM decision through `AgentHarness.send_message`; when the
  pool contains a single candidate, it SHALL skip the LLM round trip.
  *Code:* `Models::MetaAgentSelector`.

- [x] **MODEL-SELECTION-003** — When rules-based selection is used, the system
  SHALL derive a complexity score, map it to a tier, rank compatible models
  within that tier, and fall back to the broader compatible pool when the tier
  has no active candidates.
  *Code:* `Models::RulesBasedSelector`.

- [x] **MODEL-SELECTION-004** — When the run-level selection contract is
  persisted, the system SHALL require `tier` even when `llm_model` is nil so
  later execution paths can treat the tier as the durable routing contract.
  *Code:* `ModelSelection`.

- [x] **MODEL-SELECTION-005** — When Codex subscription auth is used, the
  system SHALL filter known ChatGPT-Codex-incompatible catalog models before
  default tier selection. GPT-5.6 Luna, Terra, and Sol SHALL remain active
  subscription-compatible candidates with low/mid/high tier labels. A
  runner-local replacement verified under RUNNER-FALLBACK-008 SHALL override
  stale catalog/static compatibility for that runner/auth context, subject to
  project policy and operator disables. Subscription runs SHALL participate in
  normal model selection and persist the selected tier.
  *Code:* `Runners::ModelCompatibility`, `Runners::DefaultTierModelIds`, `Models::Select`.

- [x] **MODEL-SELECTION-006** — When a manual or API run includes an authorized
  explicit model request, the system SHALL persist it separately from selection
  and execution evidence, select that exact active policy-permitted model, and
  expose it in run details, including the API run-creation response. Automatic
  runs SHALL retain no inherited request. Invalid manual requests SHALL
  return the policy reason before any run is created. The run SHALL retain
  the canonical model ID resolved at submission, including after alias changes.
  *Code:* `AgentRun`, `Models::RequestPolicy`, `Models::Select`.

- [ ] **MODEL-SELECTION-007** — Astra and Fable catalog models, including
  versioned and provider-qualified IDs, SHALL require an explicit per-run
  request. Unknown or ambiguous aliases SHALL fail closed; defaults,
  preferences, recovery, retries and fallback SHALL not authorize them.
  Runner tier menus SHALL omit reserved models and automatic dispatch SHALL
  skip saved reserved mappings when resolving the tier. Discovery SHALL
  require a catalog identity before probing or remembering a replacement.
  *Code:* `Models::RequestPolicy`, `Models::Select`.
