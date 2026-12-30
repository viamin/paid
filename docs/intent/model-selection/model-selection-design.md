---
parent: PAID
prefix: MODEL-SELECTION
---

# Low-Level Design: Model Selection

> Companion to [`docs/high-level-design.md`](../../high-level-design.md) and
> [RDR-008](../../rdrs/RDR-008-model-selection.md). This LLD documents the
> shipped hybrid selector, its persistence contract, and its tier-aware
> candidate routing.

## Purpose

Paid chooses a model per run, but the choice must be both adaptive and auditable.
The shipped design combines deterministic override paths, an LLM meta-agent,
and a rules fallback while persisting every accepted choice as data on the run.

## Selection Flow

`Models::Select` is the orchestration entry point. It applies selectors in this
order:

1. explicit per-run model request,
2. explicit project-required model,
3. quality-recovery escalation,
4. project preferred models,
5. tenant-level model preference,
6. meta-agent selection,
7. rules-based fallback.

If no compatible selection survives policy and runner-compatibility checks,
Paid records a no-selection decision log instead of persisting an invalid
`ModelSelection`.

## Persistence Contract

Accepted selections are stored in `model_selections` and linked to the run. The
stored record includes:

- the chosen `llm_model` when one is available,
- `selector_type`,
- ranked `candidates`,
- the final `tier`,
- selection duration,
- and any quality-recovery escalation metadata.

This record is the run-level audit object for model choice.

## Per-run requests and reserved families

`AgentRun#requested_model` and `requested_model_source` retain a one-run pin
separately from `ModelSelection` and attempt evidence. Automatic runs retain no
model value and cannot inherit a prior pin. Astra and Fable catalog models are
excluded from automatic selection, defaults, preferences, recovery and fallback;
only an explicit request resolved against an active, unambiguous catalog row can
select them. Runner tier menus and defaults omit reserved models. Automatic
dispatch skips saved reserved mappings and continues in tier priority order.
Manual creation validates the request against the catalog and project policy
before queuing any runs. Manual and imported requests store the canonical ID
resolved at submission. A later alias change cannot redirect the run.
Dispatch repeats validation for each runner, even without a selection record.
Conflicting active aliases and exact catalog matches fail closed.
Provider-qualified IDs resolve only when their provider matches the
catalog row. Project provider routing, exclusions, runner compatibility, budget
and credential admission remain in force.

## Candidate Routing

### Meta-agent

`Models::MetaAgentSelector` uses `AgentHarness.send_message` to pick from the
currently eligible candidate pool. The candidate pool is constrained by:

- runner/provider compatibility,
- project exclusions,
- and the initial tier derived from the rules-based complexity estimate.

Codex subscription runs participate in normal model selection and persist the
selected tier; subscription authentication must not bypass selection.
Codex subscription runners use the agent-harness compatibility contract for
catalog defaults. GPT-5.6 Luna, Terra, and Sol have subscription support and
retain their low/mid/high tier labels. A verified runner-local replacement from
RUNNER-FALLBACK-008 takes precedence over stale catalog or static compatibility
information, while explicit project restrictions and operator disables still
apply. Catalog refreshes do not erase execution evidence. Model recovery may
supply an explicit policy-filtered candidate pool to the meta-agent and allow
another tier when no suitable same-tier candidate remains.

When only one candidate remains, the selector skips the LLM round trip and
returns that candidate directly.

### Rules fallback

`Models::RulesBasedSelector` computes a complexity score from run context,
maps that score to a tier via `Models::TierForComplexity`, and ranks
compatible candidates within that tier. If the tier has no active candidates,
it falls back to the broader compatible pool so missing tier data does not
leave the run unselectable.

## Accepted Divergence

RDR-008's older raw RubyLLM examples are superseded. The production selector
uses `agent_harness` for meta-agent calls. Selection-time affordability
filtering is not a hard prerequisite of the current design; budget and policy
signals are logged and enforced elsewhere in the run lifecycle.

## References

- `app/services/models/select.rb`
- `app/services/models/meta_agent_selector.rb`
- `app/services/models/rules_based_selector.rb`
- `app/models/model_selection.rb`
