---
parent: PAID
prefix: PROMPT-EVOLUTION
---

# Low-Level Design: Prompt Evolution

> Companion to [`docs/high-level-design.md`](../../high-level-design.md) and
> [RDR-009](../../rdrs/RDR-009-prompt-evolution.md). This LLD documents the
> shipped prompt-version mutation, review, and live-assignment paths.

## Purpose

Paid treats prompts as versioned data that can be measured, mutated, reviewed,
and assigned at runtime. The implemented design has two distinct paths:

1. **offline evolution** — generate and persist new prompt versions from prior
   run outcomes; and
2. **live runtime assignment** — attach the active or assigned prompt version
   to an agent run so quality data stays attributable to a concrete version.

## Evolution Path

`Workflows::PromptEvolutionWorkflow` coordinates the evolution pass:

- sample recent runs,
- generate mutations,
- persist variant prompt versions,
- and create the A/B test that will gather live outcome data.

The workflow exits early with `no_candidates` or `no_mutations` when there is
not enough signal to continue.

## Temporal Replay Compatibility

Prompt-evolution histories use Paid's `json/plain` converter at workflow start
and during replay. The worker must use `Paid.temporal_worker_client`, and the
replay verifier must use `Paid::TemporalDataConverter`; substituting the SDK
default converter can produce a different initial command for the same history.
Compatibility preserves the original workflow/run identity, project scope,
activity routing, admitted work, and budget decisions. It does not authorize a
workflow reset, cancellation, termination, replacement evolution pass, or a
claim that a running execution is healthy. A separately authorized operator
recovery records the loaded worker identity and pinned-history progress before
and after recovery.

`Workflows::PromptEvolutionWorkflow` resolves the `PromptEvolution::SampleRuns`
defaults it forwards to the sampling activity when the workflow file loads at
worker boot. A cold worker that resolves them from inside `execute` instead
triggers Zeitwerk's Monitor-locked autoload on the workflow thread, which
Temporal's illegal-call tracer rejects as nondeterminism, so the workflow task
fails and the execution keeps retrying without doing business work. The
cold development-worker replay check covers this boot path; the eager-loaded
in-process replay fixtures cannot.

## Variant Persistence and Review Gates

`PromptEvolution::CreateVariants` persists each mutation as a pending
`PromptVersion` with evolution provenance and parent-version lineage.

- If `prompt.requires_review?` is true, the new variants remain pending review
  and `current_version` is unchanged.
- If `prompt.requires_review?` is false, the first variant is auto-approved and
  promoted to `current_version`.

When auto-promotion activates a new variant for a paused project, Paid also
auto-resumes the project from the quality pause.

## Runtime Assignment

`Activities::RunAgentActivity` assigns running goal-wrapper A/B tests before
rendering the effective prompt for issue-goal, review-goal, and enhance-issue
runs. The assigned prompt version is stored on `agent_run.prompt_version` so
subsequent metrics and outcome analysis trace back to the concrete variant that
actually ran.

## Issue-to-PR Experiments

Project-scoped `coding.issue_implementation` experiments can opt into issue
cohorts. Enrollment occurs on the first ordinary, non-synthetic implementation
request after the experiment starts; pre-existing work, custom initial prompts
and governed TDD runs are excluded. A persisted cohort selects an immutable
implementation version and a paired repair version. Retries, published PR
reviews and repairs inherit membership. Independent review prompts do not change.
Cancellation stops enrollment and new treatment selection while preserving
assignment history. Already prepared prompts and running work retain their
snapshot; rebuilding a prompt after cancellation uses the current default.
PR preparation records the version actually rendered and keeps the assigned
repair version across preparation retries. Automatic quality recovery cannot
adopt an issue experiment as a quality-scored trial; it must finish that recovery
attempt as unavailable so subsequent recovery choices can proceed.

The common observation window begins at enrollment. Delivery reports retain all
cohorts, including unpublished, open and closed-unmerged work, and distinguish
observing from fully observed windows. Runs, recorded time, token coverage and
merge outcomes are descriptive measurements, not acceptance authority. Missing
merge timestamps or incomplete token observations remain explicit. Known elapsed
time and tokens are summed independently, with separate missing-coverage counts.
Failure counts include timeout, budget, authentication and rate-limit failures. Per-run
quality scoring cannot automatically stop or promote a lifecycle experiment.
Experiment configuration and reports use the existing authorized A/B surfaces.
Deleting the owning issue or experiment removes its cohort and assignment
history in foreign-key order, preserving existing project cleanup behavior.
Creating support does not enroll work or change active prompt defaults.

## Recovery Outcome Recording

When an evolved variant wins a prompt A/B test, the test records the winner on
each executing prompt-evolution recovery action without completing that action;
promotion remains the operation that completes it. Recovery results use
string-keyed JSON so an existing association value and the newly recorded
outcome cannot represent the same field twice.

## Accepted Divergence

The runtime assignment path is currently strongest for goal-wrapper prompts in
`RunAgentActivity`. Some direct prompt-building paths still resolve the current
prompt version without live A/B assignment; this is an accepted current-state
boundary, not a contradiction of the versioned prompt model.

## References

- `app/services/prompt_evolution/create_variants.rb`
- `app/temporal/activities/run_agent_activity.rb`
- `app/temporal/workflows/prompt_evolution_workflow.rb`
