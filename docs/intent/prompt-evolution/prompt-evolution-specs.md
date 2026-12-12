# EARS Specs: Prompt Evolution

> Testable claims for prompt-version mutation, review, and runtime assignment.
> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.

- [x] **PROMPT-EVOLUTION-001** — When a prompt requires review, the system
  SHALL persist evolved variants as pending prompt versions with evolution
  provenance and SHALL NOT promote them to `current_version` automatically.
  *Code:* `PromptEvolution::CreateVariants`.

- [x] **PROMPT-EVOLUTION-002** — When a prompt does not require review, the
  system SHALL auto-approve and promote the first evolved variant and SHALL
  auto-resume a quality-paused project when that variant becomes active.
  *Code:* `PromptEvolution::CreateVariants`.

- [x] **PROMPT-EVOLUTION-003** — When a run is covered by a running goal-wrapper
  prompt A/B test, the system SHALL assign the run to a prompt variant before
  rendering the effective prompt and SHALL persist the assigned prompt version
  on the run.
  *Code:* `Activities::RunAgentActivity`.

- [x] **PROMPT-EVOLUTION-004** — When the evolution workflow finds no eligible
  candidates or produces no mutations, the system SHALL stop before creating
  variants or A/B tests and SHALL return the corresponding terminal status.
  *Code:* `Workflows::PromptEvolutionWorkflow`.

- [x] **PROMPT-EVOLUTION-005** — When an evolved variant wins a prompt A/B
  test, the system SHALL merge the winner outcome into the executing recovery
  action using one string-keyed value for each field, so the JSON result remains
  valid and the recovery action stays executing until promotion.
  *Tests:* `spec/models/ab_test_complete_spec.rb`.
  *Code:* `AbTest`, `QualityRecoveryAction`.

- [x] **PROMPT-EVOLUTION-006** — When a `PromptEvolutionWorkflow` history is
  replayed, Paid SHALL use `Paid::TemporalDataConverter` so the recorded
  initial activity command remains compatible. The workflow SHALL resolve the
  `PromptEvolution::SampleRuns` defaults it forwards at workflow-file load time
  so a cold development worker never autoloads them from the workflow thread. The replay
  path SHALL preserve
  the existing execution identity, project scope, retained work, and budgets,
  and SHALL NOT cancel, reset, terminate, replace, or complete the execution.
  *Tests:* `spec/temporal/workflow_replay_fixtures_spec.rb`,
  `spec/temporal/workflow_replay_fixtures_cold_worker_spec.rb`.
  *Code:* `Paid::TemporalDataConverter`, `Paid.temporal_worker_client`,
  `Workflows::PromptEvolutionWorkflow`.
