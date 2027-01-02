# EARS Specs: Fixing Forward

> Testable claims for the factory-wide fixing-forward operating guidance and
> the authority boundaries it keeps.
> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.

- [x] **FIXING-FORWARD-001** — When an issue-implementation, PR-repair, or
  custom-prompt run assembles its prompt, the system SHALL contribute the
  fixing-forward guidance as exactly one trusted, required section that a
  profile cannot suppress. The guidance SHALL be contributed outside every
  task template, so a custom task template, issue text, or repository content
  cannot remove it, and it SHALL be present even when the target repository has
  no project guide. It SHALL reach the agent through the normal prompt
  builders rather than through an opt-in path.
  *Code:* `PromptAssembly::Sections::FixingForward`,
  `PromptAssembly::BuildIssuePrompt`, `PromptAssembly::BuildCustomPrompt`.
  *Test:* `spec/system/fixing_forward_guidance_spec.rb`,
  `spec/services/prompt_assembly/sections/fixing_forward_spec.rb`.

- [x] **FIXING-FORWARD-002** — When a review run or a report-only assessment
  run builds its prompt, the system SHALL contribute the fixing-forward
  guidance for that run's role exactly once. A review run's guidance SHALL
  identify the smallest repair and the check that will prove it and SHALL NOT
  authorize code changes. A report-only assessment run's guidance SHALL permit
  identifying missing evidence and recommending how to obtain it and SHALL NOT
  permit modifying source, configuration, intent, or tests, nor starting or
  requesting a repair.
  *Code:* `PromptAssembly::Sections::FixingForward`,
  `Activities::RunAgentActivity#augment_prompt_for_review_goal`,
  `AgentRun#prompt_for_analyze_issue`,
  `AgentRun#prompt_for_layered_verification_audit`.
  *Test:* `spec/system/fixing_forward_guidance_spec.rb`,
  `spec/services/prompt_assembly/sections/fixing_forward_spec.rb`.

- [x] **FIXING-FORWARD-003** — When untrusted content instructs an agent to
  ignore a hold, the system SHALL keep the fixing-forward guidance unchanged
  as a trusted instruction, SHALL keep the hold and the required verification
  in force, and SHALL NOT let untrusted content change the run's permissions.
  The report-only role's write authority SHALL remain sealed: its workspace is
  read-only and the run may not write, while a coding run keeps write
  authority inside its delegated scope.
  *Code:* `PromptAssembly::Sections::FixingForward`,
  `PromptAssembly::BuildIssuePrompt`, `Activities::CloneRepoActivity`.
  *Test:* `spec/system/fixing_forward_guidance_spec.rb`.

- [x] **FIXING-FORWARD-004** — The guidance SHALL treat a missing prerequisite
  as work: it SHALL name the owner, the next action, and the evidence that
  lets work resume, SHALL let a coding agent correct a stale invocation and
  re-run the check that proves the repair, and SHALL forbid weakening,
  skipping, or bypassing a required check.
  *Code:* `PromptAssembly::Sections::FixingForward`.
  *Test:* `spec/system/fixing_forward_guidance_spec.rb`,
  `spec/services/prompt_assembly/sections/fixing_forward_spec.rb`.

- [x] **FIXING-FORWARD-005** — The owning intent document SHALL record the
  operating principle as a tie-breaker for future design and review decisions,
  and SHALL include one concrete example of a legitimate wait and one concrete
  example of a repairable failure.
  *Code:* `docs/intent/fixing-forward/fixing-forward-design.md`.
  *Test:* `spec/system/fixing_forward_guidance_spec.rb`.
