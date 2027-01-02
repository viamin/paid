---
parent: PAID
prefix: FIXING-FORWARD
---

# Low-Level Design: Fixing Forward

> Companion to [`docs/high-level-design.md`](../../high-level-design.md). This
> LLD records the factory-wide operating principle that Paid treats an obstacle
> as work to resolve, the authority each agent role keeps, and where the
> guidance reaches agents.

## Purpose

The high-level design extends its *Learn through forward work* tenet to the
whole factory: an obstacle is work to resolve. Prefer correcting the cause and
verifying the result over waiting, retrying unchanged work, or working around
the problem. Stop only the action that needs the missing condition, continue
the independent work inside the delegated scope, and, when a wait is
unavoidable, name the owner, the next action, and the evidence that lets work
resume.

This LLD scopes that principle as operating guidance for every Paid agent, and
scopes the boundaries it must not cross. It does **not** scope scheduling,
merge decisions, queue admission, or retry policy — those have their own
acceptance criteria.

## The operating principle

Paid's agents meet obstacles constantly: a stale test path, a missing
credential, a dependency that will not install, a check that fails for a
reason outside the change. The default response is to resolve the obstacle, not
to stop.

- **Correct the cause and verify.** The remedy is the repair, and the repair
  is proved by running the check that failed.
- **Do not retry unchanged work.** Repeating the same failing action is not
  progress; change the cause, the invocation, or the scope.
- **Do not work around the problem.** Skipping a check, weakening an
  assertion, or silencing a failure is not a repair.
- **Stop only the blocked action.** Independent work inside the delegated
  scope continues.
- **A wait is a named handoff.** When the missing condition is outside the
  agent's authority, the wait names the owner, the next action, and the
  evidence that lets work resume.

Every project policy, explicit hold, trust boundary, and required verification
stays in force. Fixing forward never means fixing past a boundary.

## Roles and authority

The guidance is scoped to the authority the run already has. It never widens
it.

| Role | Goals | May | May not |
| --- | --- | --- | --- |
| Coding | `create_pr` (issue implementation, PR repair, custom template) | repair the cause, correct a stale invocation, re-run the check | exceed the delegated scope |
| Review | `review` | identify the smallest repair and the check that will prove it | change the reviewed code |
| Report-only | `analyze_issue`, `maintenance`, `layered_verification_audit` | identify missing evidence and recommend how to obtain it | modify source, configuration, intent, or tests; start or request a repair |

The report-only goals are exactly the goals Paid already denies write
authority to: text-only analysis runs, and the report-only investigations whose
workspace `CloneRepoActivity` seals read-only. The guidance restates that
boundary for the agent; it does not create it.

## Delivery

The guidance is one trusted instruction with a single source of truth,
`PromptAssembly::Sections::FixingForward`. It is contributed outside every
tenant-editable task template, so a custom template, a target repository
without a project guide, or an untrusted instruction cannot remove it or
rewrite it.

| Prompt | Contribution point |
| --- | --- |
| Issue implementation | `PromptAssembly::BuildIssuePrompt` — required `fixing_forward` section |
| PR repair, custom template, report-only maintenance | `PromptAssembly::BuildCustomPrompt` — required `fixing_forward` section |
| Review | `Activities::RunAgentActivity#augment_prompt_for_review_goal` — appended to the rendered review prompt |
| Report-only assessment | `AgentRun#prompt_for_analyze_issue`, `AgentRun#prompt_for_layered_verification_audit` — appended to the assessment prompt |

A PR follow-up prompt is prepared by `Prompts::BuildForPr` and materialized
into the run's `custom_prompt`; it is assembled through
`PromptAssembly::BuildCustomPrompt` at execution, which is where its single
copy of the guidance is contributed.

The assembly builders contribute the guidance unconditionally, outside every
task template, so no task text, repository content, or untrusted instruction
can remove it. The review path appends it idempotently, so a review template
that already renders the guidance keeps one copy.

## Decision tie-breaker

For future design and review decisions, this principle breaks the tie between
"stop and wait" and "repair and continue".

- **A legitimate wait.** A merged pull request changes a published interface
  contract, and only the interface owner can accept that break for external
  consumers. The decision is outside the agent's authority: stop the work that
  depends on it, name the owner and the decision, continue the independent
  work, and resume when the owner records the decision.
- **A repairable failure.** The required check names
  `spec/models/renamed_example_spec.rb`, and the file was renamed to
  `spec/models/example_spec.rb` by the change under test. The cause is in the
  workspace: correct the invocation to the current path, re-run the check, and
  keep the check in force. Nothing is waiting on anyone.

The distinction is authority, not effort: a wait is legitimate when the missing
condition belongs to someone else, and a repair is legitimate whenever the
cause is inside the delegated scope.

## Boundaries

- The guidance changes no scheduling, admission, retry, or merge decision.
- It changes no trust classification. Untrusted content stays excluded, and an
  untrusted instruction to ignore a hold cannot change the trusted section or
  the run's permissions.
- It grants no write authority. A report-only role still cannot write, and the
  sealed workspace and read-only proxy remain the enforced boundary.
- It never relaxes a required check, an explicit hold, or a project policy.

## References

- `app/services/prompt_assembly/sections/fixing_forward.rb`
- `app/services/prompt_assembly/build_issue_prompt.rb`
- `app/services/prompt_assembly/build_custom_prompt.rb`
- `app/temporal/activities/run_agent_activity.rb`
- `app/models/agent_run.rb`
- `docs/intent/prompt-assembly/prompt-assembly-design.md`
