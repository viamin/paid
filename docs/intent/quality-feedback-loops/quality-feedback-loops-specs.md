# EARS Specs: Quality Feedback Loops

- [x] **QUALITY-LOOPS-014** — A scheduled mutation sweep SHALL provision the
  configured services, check out the default branch inside the isolated
  execution workspace without provider credentials, and read the current
  report before cleanup, allowing a bounded wait for publication. Bundler-based
  sweeps SHALL prepare locked dependencies and identify missing prerequisites.
  A Bundler-based sweep SHALL require the locked gems to be present in the
  execution runtime, through an installed bundle path, system gems, a vendored
  cache, or a prepared dependency image. It SHALL use the verified frozen bundle
  for the mutation command, restrict dependency preparation to local Git
  transports, and report an unmet runtime prerequisite instead of a mutation
  result.
  Paid SHALL apply the restricted network policy and scope the proxy token to
  Git operations. Paid SHALL retry an empty successful report read once
  without rerunning the mutation command. A failed check SHALL invalidate any earlier score. Paid SHALL score only positive, consistent
  mutation counts, including completed sweeps with survivors. It SHALL record
  failed stages and exit codes without assigning scores for missing, empty,
  invalid or errored reports. For container-backed pre-commit checks Paid
  SHALL preserve the current result for subsequent quality collection.
  *Tests:* `spec/services/mutation_sweeps/run_spec.rb`,
  `spec/services/mutant_results_reader_spec.rb`,
  `spec/services/pre_commit_requirements/evaluate_spec.rb`,
  `spec/services/quality_metrics/collect_mutation_score_spec.rb`,
  `spec/services/quality_feedback/parse_mutant_spec.rb`,
  `spec/services/containers/provision_spec.rb`,
  `spec/services/containers/git_operations_spec.rb`,
  `spec/integration/mutation_scoring_consistency_spec.rb`,
  `spec/paid/lid_entry_point_annotations_spec.rb`.
  *Code:* `MutationSweeps::Run`, `MutantResultsReader`,
  `PreCommitRequirements::Evaluate`, `QualityMetrics::CollectMutationScore`,
  `QualityFeedback::ParseMutant`,
  `Containers::Provision`, `Containers::GitOperations`.

- [x] **QUALITY-LOOPS-013** — During local agent execution, required issue, PR
  and custom-task prompt rules SHALL require focused tests or a locally supported
  impact-selected subset, prohibit full-suite execution and full-suite fallback,
  and require attributable results and missing-capability reporting. Generated
  language hooks SHALL NOT run whole test suites and SHALL retain lint, mutation
  and TDD guards. Reinstallation SHALL atomically refresh Paid-owned hooks while
  preserving repository-owned hooks and the prior hook on preparation failure.
  A failed Paid-owned refresh SHALL stop agent preparation instead of executing
  with the obsolete hook.
  Hook guidance SHALL NOT claim tests ran automatically. Paid
  RSpec SHALL reject full-suite execution when `AGENT_RUN_ID` is present, while
  permitting explicit file or example subsets, mutation discovery and non-agent
  full-suite execution. Legacy wording corrections SHALL apply to trusted
  templates before interpolation and SHALL preserve supplied variable content.
  *Code:* `PromptAssembly::Sections::SafetyRules`, `Containers::QualityHooks`,
  `Paid::AgentTestScope`.
  *Test:* `spec/services/containers/git_operations_spec.rb`,
  `spec/services/containers/quality_hooks_spec.rb`,
  `spec/paid/agent_test_scope_spec.rb`,
  `spec/services/prompt_assembly/sections/safety_rules_local_verification_spec.rb`.

- [x] **QUALITY-LOOPS-011** — After a review-goal agent returns, Paid SHALL
  retain change detection and normal review completion without running coding
  pre-commit requirements or automatically committing workspace changes.
  Reviewer-directed validation and review publication SHALL retain their
  existing behavior. Coding goals SHALL retain effective pre-commit checks,
  failure policies and automatic commits.
  *Code:* `app/temporal/activities/run_agent_activity.rb`.
  *Test:* `spec/temporal/activities/run_agent_activity_spec.rb`.

- [x] **QUALITY-LOOPS-010** — Managed check recipes SHALL default to running
  before commits. Authorized account, project and user settings SHALL preserve
  an explicit `run_before_commit` choice, including specialized forms and
  read-only summaries. Automatic mutation reporting and sweep discovery SHALL
  exclude acceptance-only mutation recipes. When it is false, ordinary pre-commit
  evaluation and automatic mutation hooks SHALL NOT execute that recipe, while
  enabled recipes remain available through normal scoped prerequisite and
  acceptance resolution. Disabled overrides, authorization, failure policies
  and existing recipes SHALL retain their behavior.
  *Test:* `spec/models/pre_commit_requirement_spec.rb`,
  `spec/services/pre_commit_requirements/evaluate_spec.rb`,
  `spec/services/containers/quality_hooks_spec.rb`,
  `spec/services/quality_metrics/dashboard_stats_spec.rb`,
  `spec/jobs/scheduled_mutation_sweep_job_spec.rb`,
  `spec/requests/projects/pre_commit_requirements_spec.rb`.

> Testable claims for the current shipped quality/backpressure mechanisms that
> replaced the draft shapes from RDR-013. Status markers: `[x]` implemented ·
> `[ ]` active gap · `[D]` deferred. Each ID is a grep target across specs,
> tests, and code (`grep -r QUALITY-LOOPS-001`).

- [x] **QUALITY-LOOPS-001** — The system SHALL resolve effective managed-project
  check recipes by merging account-, user-, and project-scoped
  records by name with precedence `project > user > account`, and a disabled
  override SHALL suppress an inherited requirement with the same name.
  *Code:* `app/models/pre_commit_requirement.rb`.
  *Test:* `spec/models/pre_commit_requirement_spec.rb`.

- [x] **QUALITY-LOOPS-002** — When pre-commit requirements are evaluated for an
  agent run, the evaluator SHALL execute the effective requirements enabled for
  pre-commit execution for the run
  user/owner in the container, SHALL treat warn-mode failures as non-blocking,
  and SHALL treat block/auto-fix failures as blocking run feedback.
  *Code:* `app/services/pre_commit_requirements/evaluate.rb`.
  *Test:* `spec/services/pre_commit_requirements/evaluate_spec.rb`.

- [x] **QUALITY-LOOPS-003** — When a resolved requirement is a mutation test,
  the quality loop SHALL route the command through the canonical results
  directory and SHALL surface surviving mutations as structured quality
  feedback instead of pass-through command output only.
  *Code:* `app/services/pre_commit_requirements/evaluate.rb`,
  `app/services/containers/quality_hooks.rb`.
  *Test:* `spec/services/pre_commit_requirements/evaluate_spec.rb`,
  `spec/services/containers/quality_hooks_spec.rb`.

- [x] **QUALITY-LOOPS-004** — When a DB-dependent language project has a
  configured database service that lacks successful provisioning evidence,
  focused database-dependent verification SHALL remain unavailable and installed
  mutation hooks SHALL use no-ops so commits are not trapped behind
  infrastructure-dependent hook failures. Automatic full-suite hooks remain
  disabled for all languages (QUALITY-LOOPS-013); in a polyglot repo only
  DB-dependent focused verification is gated. The same runtime-plan and
  provisioning signal SHALL drive prompt construction (issue/PR instructions,
  safety rules, and test-command resolution) so the prompt and the pre-commit
  hook do not tell the agent contradictory things about whether
  database-dependent verification can run (POLYGLOT-TEST-011).
  Each skipped test or mutation hook SHALL be recorded as `not_executed` with
  reason `database_service_provisioning_unavailable`, never as a passing check.
  *Code:* `app/services/containers/quality_hooks.rb`,
  `app/services/prompts/language_commands.rb`,
  `app/services/prompts/service_container_sections.rb`,
  `app/services/prompt_assembly/sections/issue_task.rb`,
  `app/services/prompt_assembly/sections/safety_rules.rb`.
  *Test:* `spec/services/containers/quality_hooks_spec.rb`,
  `spec/services/prompts/language_commands_spec.rb`,
  `spec/services/prompt_assembly/build_issue_prompt_spec.rb`,
  `spec/services/prompts/build_for_issue_spec.rb`,
  `spec/services/prompts/build_for_pr_spec.rb`.

- [x] **QUALITY-LOOPS-012** — When a configured database service lacks
  successful provisioning evidence for a run, quality hooks SHALL retain the
  existing `not_executed` outcome while recording the concrete provisioning
  limitation. They SHALL not record that outcome for a project whose runtime
  plan has no external database service, so SQLite and database-free projects
  retain their configured verification commands.
  *Code:* `app/services/containers/quality_hooks.rb`,
  `app/services/prompts/service_container_sections.rb`.
  *Test:* `spec/services/containers/quality_hooks_spec.rb`,
  `spec/services/prompts/service_container_sections_spec.rb`.

- [x] **QUALITY-LOOPS-005** — The quality-gate activity SHALL block automatic
  work when the rolling recent quality metrics breach the configured gate, but
  SHALL bypass manual runs and priority-labeled issue/PR work, and SHALL record
  the gate result into workflow state when a workflow ID is supplied.
  *Code:* `app/temporal/activities/check_quality_gate_activity.rb`.
  *Test:* `spec/temporal/activities/check_quality_gate_activity_spec.rb`.

- [x] **QUALITY-LOOPS-006** — The review-bot trigger parser SHALL preserve the
  ordered reviewer chain from `request_logins` when present and SHALL fall back
  to the legacy single `request_login` field when the array is absent or empty.
  *Code:* `app/services/automation/review_bot_trigger.rb`.
  *Test:* `spec/services/automation/review_bot_trigger_spec.rb`.

- [x] **QUALITY-LOOPS-008** — Project-scoped quality-gate breach detection
  (`QualityMetrics::EvaluateGate` and
  `Activities::CheckQualityGateActivity#threshold_breaches`) SHALL read
  enabled `QualityThreshold` records scoped to the reserved
  `goal_type: "all"` sentinel, uniquely per project and metric type,
  evaluating both an optional `min_value` floor and an optional `max_value`
  ceiling, and SHALL exclude those records from the goal-scoped
  `.effective_for`/`.configurable_for` default and override resolution used
  by quality-pause and the quality dashboard.
  *Code:* `app/models/quality_threshold.rb`,
  `app/services/quality_metrics/evaluate_gate.rb`,
  `app/temporal/activities/check_quality_gate_activity.rb`.
  *Test:* `spec/models/quality_threshold_spec.rb`,
  `spec/services/quality_metrics/evaluate_gate_spec.rb`,
  `spec/temporal/activities/check_quality_gate_activity_spec.rb`.

- [x] **QUALITY-LOOPS-007** — The project pre-commit requirements surface
  SHALL provide a dedicated warden security-scan fieldset managing the
  requirement named `warden_scan` with `check_type: "security_scan"`, SHALL
  default a new one to `failure_behavior: "warn"` and to
  `PreCommitRequirement::WARDEN_DEFAULT_COMMAND` (`warden-scan`), SHALL keep
  that requirement's validation errors inside the warden fieldset (out of the
  generic add/update forms), and SHALL still list unrelated `security_scan`
  requirements in the generic list. `security_scan` commands SHALL execute
  verbatim in the container with no evaluator special-casing.
  *Code:* `app/models/pre_commit_requirement.rb`,
  `app/controllers/projects/pre_commit_requirements_controller.rb`,
  `app/views/projects/pre_commit_requirements/index.html.erb`.
  *Test:* `spec/models/pre_commit_requirement_spec.rb`,
  `spec/requests/projects/pre_commit_requirements_spec.rb`.

- [x] **QUALITY-LOOPS-009** — Quality scoring and aggregate dashboard metrics
  SHALL use persisted main-agent-work evidence when the legacy `iterations`
  counter is zero, so a successful main runner attempt with recorded output is
  not excluded from the quality signal or reported as zero work.
  *Code:* `app/models/agent_run.rb`, `app/services/quality_metrics/collect.rb`,
  `app/services/dashboard/stats.rb`.
  *Test:* `spec/services/quality_metrics/collect_spec.rb`,
  `spec/services/dashboard/stats_spec.rb`.

- [x] **QUALITY-LOOPS-012** — Quality collection SHALL aggregate statistics for
  the versions exposed to a run in one query, preserving distinct run counts,
  automated scored-metric and scoreable-run filters, tenant boundaries and
  four-decimal averages. It SHALL reset empty exposed groups to zero/null and
  leave unexposed versions unchanged.
  *Code:* `QualityMetrics::Collect`.
  *Test:* `spec/services/quality_metrics/collect_style_guide_version_stats_spec.rb`,
  `spec/services/quality_metrics/collect_spec.rb`.
