# EARS Specs: Prompt Assembly

> Testable claims for cross-run prompt trust enforcement and quarantine.
> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.

- [x] **PROMPT-ASSEMBLY-033** — When a coding prompt includes required safety
  instructions, the system SHALL provide bounded GitHub proxy access using both
  run-identity and proxy-token headers for ordinary, test-writing and
  database-unavailable runs. The instructions SHALL prohibit credential
  inspection and require reporting denied required operations as blockers
  rather than human feedback or completed work.
  *Code:* `PromptAssembly::Sections::SafetyRules`.
  *Test:* `spec/services/prompt_assembly/sections/safety_rules_spec.rb`.

- [x] **PROMPT-ASSEMBLY-001** — When a GitHub comment's author is an
  allowlisted human collaborator, the system SHALL classify the comment as
  trusted; when the author cannot be proven trusted (missing identity or not
  allowlisted), the system SHALL classify it as excluded rather than trusted.
  *Code:* `PromptAssembly::Trust`, `PromptAssembly::TrustedInput`.

- [x] **PROMPT-ASSEMBLY-002** — When a comment is authored by the project's
  GitHub App bot and carries a recognized Paid-generated marker, the system
  SHALL classify it as trusted; unrecognized bot content and spoofed markers
  from untrusted authors SHALL be excluded.
  *Code:* `PromptAssembly::Trust`.

- [x] **PROMPT-ASSEMBLY-003** — When repository-derived code/docs or knowledge
  content is rendered into a prompt, the system SHALL present it as quarantined
  context with explicit framing that instructions inside the quoted context
  must be ignored.
  *Code:* `PromptAssembly::Section`, `Knowledge::ContextBundle::Build`.

- [x] **PROMPT-ASSEMBLY-004** — When GitHub content is excluded from a prompt,
  the system SHALL represent it only as counts/provenance (kind, source, author,
  reason) and SHALL NOT include its body in prompt text.
  *Code:* `PromptAssembly::TrustedInput`, `PromptAssembly::Result`.

- [x] **PROMPT-ASSEMBLY-005** — When a profile disables optional sections, the
  assembler SHALL still include safety-critical (`required`) sections that are
  applicable.
  *Code:* `PromptAssembly::Profile`, `PromptAssembly::Build`.

- [x] **PROMPT-ASSEMBLY-006** — When a section is missing or declares invalid
  trust metadata, the assembler SHALL fail closed by raising before producing
  prompt text.
  *Code:* `PromptAssembly::Section`, `PromptAssembly::Build`.

- [x] **PROMPT-ASSEMBLY-007** — The prompt trust policy SHALL reuse the
  existing `Project#trusted_github_user?` allowlist (via
  `Prompts::BuildForIssue.fetch_trusted_comments` and
  `Prompts::BuildForPr.select_trusted_comments`) rather than introduce a second
  allowlist policy. When trusted-comment retrieval is unavailable, the prompt
  assembly SHALL retain the empty-comment fallback and record the affected issue
  identifier as unavailable coverage in the trusted-comments provenance.
  *Code:* `PromptAssembly::Trust`, `PromptAssembly::BuildIssuePrompt`.

- [x] **PROMPT-ASSEMBLY-008** — When the `prompt_assembly` feature flag is
  enabled for a run's project, the migrated runner-time goal wrappers
  (create-issue, review, enhance-issue, interactive verification) SHALL be
  contributed as explicit `PromptAssembly::Section`s with trust metadata.
  *Code:* `PromptAssembly::GoalAssembly`,
  `Activities::RunAgentActivity#augment_prompt_for_goal`.

- [x] **PROMPT-ASSEMBLY-009** — When the `prompt_assembly` feature flag is
  enabled, a queue-time custom prompt SHALL NOT bypass required safety
  sections: the goal-wrapper assembly runs after `effective_prompt` resolves
  the base text and marks the migrated goal sections `required`, so
  customization cannot suppress them.
  *Code:* `Activities::RunAgentActivity#augment_prompt_for_goal`,
  `PromptAssembly::GoalAssembly`, `PromptAssembly::Profile`.

- [x] **PROMPT-ASSEMBLY-010** — The run metadata SHALL contain a prompt
  assembly digest and section-level provenance (key, source, trust level,
  required flag, inclusion reason) for migrated goals; section bodies SHALL NOT
  be persisted in provenance.
  *Code:* `PromptAssembly::Result#provenance`, `AgentRun#record_prompt_assembly!`,
  `RunProvenanceBuilder#prompt_provenance`.

- [x] **PROMPT-ASSEMBLY-011** — When PR follow-up runs build their prompt with
  the `prompt_assembly` feature flag enabled, the system SHALL assemble
  sections through `PromptAssembly::Build`, classify PR review thread comments
  and PR conversation comments by author trust, exclude untrusted comments from
  the prompt text, and persist section provenance on the `prepare_pr_prompt`
  phase.
  *Code:* `Prompts::BuildForPr`, `Activities::PreparePrPromptActivity`.

- [x] **PROMPT-ASSEMBLY-012** — The system SHALL resolve assembly profiles
  deterministically from global defaults through account and project
  configuration to goal-specific overrides. Customization SHALL allow
  disabling optional non-safety sections, reordering optional sections,
  and setting budgets for knowledge/style/marketplace context. The
  resolution SHALL reject any attempt to disable, reorder, or budget
  safety-critical (required) sections.
  *Code:* `PromptAssembly::Profile`, `PromptAssembly::ProfileResolution`,
  `PromptAssembly::Build`.

- [x] **PROMPT-ASSEMBLY-013** — The system SHALL record a content-addressable
  fingerprint of the resolved profile and a SHA-256 digest of the final
  prompt text in the assembly result and in the agent-run provenance for the
  `prompt_assembly` cohort. The provenance SHALL display ordered included and
  skipped sections with their trust levels, source records, trusted/excluded
  content counts, and budget decisions.
  *Code:* `PromptAssembly::Result`, `PromptAssembly::Build`,
  `RunProvenanceBuilder`, `Activities::PreparePrPromptActivity`.

- [x] **PROMPT-ASSEMBLY-014** — When a create_pr run builds its
  issue-implementation prompt, the system SHALL assemble it through
  `PromptAssembly::Build` via `PromptAssembly::BuildIssuePrompt` — ordered,
  provenance-tracked section providers — and SHALL persist the assembly
  provenance (digest, included section keys, sources, trust levels, required
  flags, plus skipped counts/reasons) on the run's `external_metadata`.
  *Code:* `PromptAssembly::BuildIssuePrompt`, `AgentRun#prompt_for_issue`,
  `AgentRun#persist_prompt_assembly_provenance!`.

- [x] **PROMPT-ASSEMBLY-015** — The non-negotiable safety rules SHALL be
  contributed as a required section (`required: true`) so the assembler always
  includes them and never suppresses them; the rules SHALL appear exactly once
  in the assembled prompt and SHALL NOT be embedded in the DB-stored
  issue-implementation template.
  *Code:* `PromptAssembly::Sections::SafetyRules`,
  `PromptAssembly::BuildIssuePrompt`, `Prompts::BuildForIssue`.

- [x] **PROMPT-ASSEMBLY-016** — Unless `FeatureFlags.enabled?(:prompt_assembly,
  project:)` is true, PR prompt construction and runner-time goal augmentation
  SHALL use the legacy prompt builder path and SHALL record
  `legacy_prompt_builder` on run metadata/provenance; enabled projects SHALL
  record `prompt_assembly`.
  *Code:* `FeatureFlags`, `Prompts::BuildForPr`,
  `Activities::PreparePrPromptActivity`, `Activities::RunAgentActivity`,
  `AgentRun#record_prompt_builder!`, `RunProvenanceBuilder#prompt_provenance`.

- [x] **PROMPT-ASSEMBLY-017** — When
  `FeatureFlags.enabled?(:prompt_assembly_shadow_compare, project:)` is true
  for a PR prompt preparation run, the system SHALL build both the legacy and
  PromptAssembly PR prompts for the same inputs, SHALL serve only the selected
  prompt-builder path, and SHALL persist a data-only comparison with digests,
  byte counts, capped samples, and match status on the `prepare_pr_prompt`
  phase metadata.
  *Code:* `Activities::PreparePrPromptActivity`, `FeatureFlags`.

- [x] **PROMPT-ASSEMBLY-018** — For `review_feedback` PR follow-up runs, the
  system SHALL treat bot-authored unresolved review threads as actionable
  follow-up context rather than blocking prompt preparation solely because the
  bot comments are excluded from prompt instructions. Prompt preparation SHALL
  raise `ReviewFeedbackContextBlocked` when standalone review retrieval is
  unavailable or incomplete, or when at least one unresolved human-authored
  review thread exists and neither its comments nor a current trusted
  standalone review body are prompt-eligible. A successful empty review fetch
  SHALL remain distinct from unavailable context in both builder paths.
  *Code:* `Prompts::BuildForPr`, `Activities::PreparePrPromptActivity`.

- [x] **PROMPT-ASSEMBLY-026** — When a current PR has a nonblank standalone
  `COMMENTED` or `CHANGES_REQUESTED` review body from an allowlisted human or
  configured review bot, `Prompts::BuildForPr` SHALL include that body in the
  general and `review_feedback` code-review context even when no inline thread
  exists or the finding concerns an unchanged file. It SHALL bound the body by
  the prompt-comment limit and render review ID, author, submitted time, and
  reviewed commit provenance. Reviews from excluded authors SHALL never enter
  the prompt; only their body-free exclusion provenance may be recorded. A
  configured Paid Agent review that records its machine-readable clean verdict
  or configured review-bot summary matching the shared clean-review classifier
  SHALL not enter repair context despite its nonblank `COMMENTED` body. The
  latest review state from an eligible author SHALL supersede that author's
  earlier body, and standalone review bodies SHALL not produce resolvable
  inline-thread IDs or authority. Review collection SHALL remain complete
  within its finite page and rate budgets; a remaining next page at either budget SHALL
  report unavailable context rather than expose an old prefix as the latest
  review state. A configured bot's `COMMENTED` body with associated inline
  comments SHALL not be rendered as standalone context; its trusted inline
  threads retain their existing lifecycle. Unavailable associated-comment
  state SHALL block focused review-feedback preparation in both builders,
  rather than being treated as a successful empty comment inventory.
  *Code:* `GithubClient#pull_request_reviews`, `Prompts::BuildForPr`.
  *Test:* `spec/services/prompts/build_for_pr_spec.rb`,
  `spec/services/github_client_spec.rb`,
  `spec/temporal/activities/prepare_pr_prompt_activity_spec.rb`.

- [x] **PROMPT-ASSEMBLY-019** — When `AgentRun#effective_prompt` resolves a
  non-empty `custom_prompt` (whether supplied manually, materialized from a
  queue-time PromptVersion, or generated for a code-scanning remediation
  aside), the prompt SHALL still include the non-negotiable safety rules
  (`PromptAssembly::Sections::SafetyRules`) and the settings-derived
  `PromptAssembly::Sections::ServiceEnvironment` as `required: true`
  sections assembled through `PromptAssembly::Build`, so profile suppression
  or template overrides cannot omit them and the custom task text is
  preserved verbatim. Provenance SHALL record each required section key
  alongside the task key.
  *Code:* `AgentRun#effective_prompt`, `PromptAssembly::BuildCustomPrompt`,
  `PromptAssembly::Sections::SafetyRules`,
  `PromptAssembly::Sections::ServiceEnvironment`.

- [x] **PROMPT-ASSEMBLY-020** — When a TDD-governed `AgentRun` resolves its
  prompt (whether from an issue, a PR follow-up, a `custom_prompt`, or a
  generated/materialized prompt), the system SHALL include the run's effective TDD phase boundaries
  as a `required: true` section (`PromptAssembly::Sections::TddBoundaries`)
  assembled through `PromptAssembly::Build`, so the agent receives the same
  write-boundary contract that `Tdd::WriteGuard` enforces at the pre-commit
  hook regardless of prompt source. Materialized PR follow-ups from either
  builder SHALL receive this section once at execution through custom-prompt
  assembly.
  *Code:* `PromptAssembly::Sections::TddBoundaries`, `Tdd::WriteGuard`,
  `AgentRun#effective_prompt`.

- [x] **PROMPT-ASSEMBLY-021** — When the create_pr goal has no associated
  issue and no `code_scanning_remediation?` path, the `custom_prompt`-driven
  `effective_prompt` SHALL still produce a non-empty prompt that contains the
  service environment section (services available via env vars, "do not
  install from source" guardrail) so an issue-less manual create_pr run is not
  silently shipped without infrastructure context.
  *Code:* `AgentRun#effective_prompt`, `PromptAssembly::BuildCustomPrompt`,
  `PromptAssembly::Sections::ServiceEnvironment`.

- [x] **PROMPT-ASSEMBLY-022** — When a `custom_prompt` is provided and the
  prompt is assembled through `PromptAssembly::BuildCustomPrompt`, the
  resulting `PromptAssembly::Result#provenance[:sections]` SHALL include a
  `task.custom` entry that records the custom text's source as `:custom_prompt`
  and identifies the run; the run's `external_metadata["prompt_assembly"]`
  SHALL be populated so operators can audit which sections reached the agent.
  *Code:* `AgentRun#effective_prompt`, `PromptAssembly::BuildCustomPrompt`,
  `AgentRun#record_prompt_assembly!`.

- [x] **PROMPT-ASSEMBLY-023** — When a TDD-governed run is assembled, its
  required TDD section SHALL describe the persisted phase's allowed and
  forbidden paths, completion condition, test-review transition, and the
  phase-specific reconciliation of generic task, safety, and verification
  instructions. `test_writing` SHALL say that expected assertion failures are
  committable, that infrastructure/syntax/unrelated failures still require
  attention, and that a test commit never unlocks implementation in the same
  run; strict mode waits for human approval and non-strict mode waits for the
  automated verdict. `test_fixing` SHALL describe returning to test review
  before test edits, and `refactor` SHALL preserve frozen tests and green
  results. Required-section provenance SHALL record this phase guidance.
  *Code:* `PromptAssembly::Sections::TddBoundaries`,
  `PromptAssembly::Sections::SafetyRules`.
  *Test:* `spec/services/prompt_assembly/build_issue_prompt_spec.rb`,
  `spec/services/prompt_assembly/build_custom_prompt_spec.rb`.

- [x] **PROMPT-ASSEMBLY-024** — When an issue-implementation prompt is built
  through either the fallback/legacy task template or
  `PromptAssembly::BuildIssuePrompt`, it SHALL require a pre-implementation,
  criterion-to-verification plan: permanent system tests for important
  recurring user flows, focused unit/service tests for rules or recurring
  defects, PR-only ephemeral system/integration tests for complex one-off or
  non-essential flows, and actual inspectable evidence for human/external
  criteria. It SHALL state that a broad suite, test name, agent prose, or
  skipped job does not establish criterion coverage.
  *Code:* `PromptAssembly::Sections::IssueTask`,
  `Prompts::BuildForIssue`.
  *Test:* `spec/services/prompt_assembly/build_issue_prompt_spec.rb`,
  `spec/services/prompts/build_for_issue_spec.rb`.

- [x] **PROMPT-ASSEMBLY-034** — When the assembler contributes the
  factory-wide fixing-forward guidance, it SHALL contribute it as a
  `required: true` trusted section whose provenance records the role the run
  received, so a profile cannot suppress it and an operator can audit which
  authority the run was given. The operating principle itself, the role
  boundaries, and the decision tie-breaker are owned by the
  [fixing-forward intent](../fixing-forward/fixing-forward-specs.md).
  *Code:* `PromptAssembly::Sections::FixingForward`,
  `PromptAssembly::BuildIssuePrompt`, `PromptAssembly::BuildCustomPrompt`.
  *Test:* `spec/services/prompt_assembly/sections/fixing_forward_spec.rb`,
  `spec/services/prompt_assembly/build_issue_prompt_spec.rb`,
  `spec/services/prompt_assembly/build_custom_prompt_spec.rb`,
  `spec/system/fixing_forward_guidance_spec.rb`.

- [x] **PROMPT-ASSEMBLY-025** — When a create_pr issue-implementation or
  custom-prompt run is assembled, it SHALL include a required trusted section
  that renders the
  effective execution-time auto-merge mode and merge-phase authorization,
  bot-authored merge permission, enabled review methods, manual-review state,
  applicable human-approval posture, and effective TDD gate. The TDD gate
  SHALL use a TDD-governed run's persisted phase, because that phase controls
  its enforced write boundary even if the project setting changes after
  queueing; a run without a persisted phase SHALL render `off`, because it has
  no enforced TDD write boundary. Prompts assembled without a run SHALL render
  the current project TDD mode. The non-TDD values SHALL
  resolve through the effective runtime predicates (`auto_merge_enabled?`,
  `auto_merge_bot_authored?`, `review_enabled?`,
  and `Automation::FeatureActivation.phase_authorized?`), so a project whose runtime
  gates disable automation — including an upstream-target project holding
  legacy stored enabled values or a project with its merge phase disabled —
  SHALL see the gated-off posture. Bot-authored merge permission and
  human-approval posture SHALL follow the human-PR merge path: label-mode
  projects require effective auto-merge mode `all`, while paid-local-activation
  projects enable that path whenever effective auto-merge is enabled, including
  `dependabot_only`. The section SHALL state that CI, bot
  review, screenshots, and merge checks remain in force, and that auto-merge
  never overrides a human-only decision, repository protection, or structured
  hold. Its provenance SHALL record the resolved non-secret policy values so
  a run can be audited after settings change between queueing and execution.
  *Code:* `PromptAssembly::Sections::EffectiveMergeReviewPosture`,
  `PromptAssembly::BuildIssuePrompt`, `PromptAssembly::BuildCustomPrompt`.
  *Test:* `spec/services/prompt_assembly/build_issue_prompt_spec.rb`,
  `spec/services/prompt_assembly/build_custom_prompt_spec.rb`.
