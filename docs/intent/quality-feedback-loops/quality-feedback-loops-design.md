---
parent: PAID
prefix: QUALITY-LOOPS
---

# Low-Level Design: Quality Feedback Loops

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment covers the current shipped quality/backpressure mechanisms that
> replaced the original draft shapes in RDR-013: managed-project
> `PreCommitRequirement` resolution and evaluation, container git-hook
> installation, quality-gate admission checks, and the review-bot trigger
> parser. Paid's own repository secret/workflow scans are covered separately in
> `repo-secret-scan` and `repo-workflow-scan`; mutation-specific closeout lives
> in RDR-036 and its linked implementation/tests.

## Purpose

The original RDR-013 proposed several class shapes and feedback loops that did
not ship as written. The current system still delivers the same functional
backpressure goals through concrete mechanisms that already exist in the app:

- DB-backed pre-commit requirement records instead of generated config files
- container-installed git hooks instead of a generic per-language parser layer
- rolling quality-gate admission checks instead of a per-run retry activity
- review-bot workflow/trigger handling instead of the draft `PrReviewService`

This segment records those current mechanisms so the brownfield LID surface
tracks the software that actually runs today.

## Local agent verification

Agent runs use explicit affected-test selections. Repository-supported test
impact analysis may select that subset locally, but an unavailable or unsafe
selection must be reported; it must never fall back to a full suite inside an
agent run. Full-suite execution belongs in CI. Agents record the exact commands,
results and untested behavior; a missing capability is not a passing check.

Generated container hooks retain lint, configured mutation checks, and TDD write
guards, but do not install language-wide test commands. Agents run focused tests
explicitly before committing, subject to existing red-phase and database gates.
Required prompt rules apply this contract even to stored template versions and
custom task prompts. Hook descriptions must identify checks conditionally and
must not claim tests ran merely because a commit succeeded.

Paid's RSpec bootstrap rejects ordinary full-suite commands before loading tests
when `AGENT_RUN_ID` identifies an agent container. Example-filtered runs and
mutation discovery defer the decision until examples are selected; a before-suite
check rejects full-suite execution while allowing proper example subsets.
Legacy instruction corrections transform trusted templates before interpolating
issue bodies or other variables, preserving their original content.
Explicit subsets remain runnable;
ordinary development and CI outside agent runs retain full-suite execution.
This is a repository guard, not a shell sandbox for arbitrary managed projects.

## Effective Pre-Commit Requirements

`PreCommitRequirement` is the account/user/project-scoped source of truth for
managed-project checks. `PreCommitRequirement.resolve(project:, user:)` merges
requirements by name with precedence `project > user > account`; disabled
overrides act as tombstones that suppress inherited requirements with the same
name. The resulting enabled checks are ordered by position/name.

Each recipe defaults to running before commits. A maintainer may turn off
`run_before_commit` to keep a focused recipe available for explicitly authorized
prerequisite or mapped acceptance checks without adding it to every coding run.
The evaluator and automatic mutation hooks exclude those recipes. Resolution
still retains them, including normal override and disabled-tombstone rules, for
the authorized acceptance and prerequisite surfaces. Existing recipes retain
their pre-commit behavior.

Apply the additive migration and adopt the new evaluator in all coding workers
before registering or enabling acceptance-only recipes. An old evaluator does
not honor the new opt-out. Rollback restores those recipes to pre-commit mode
or disables them before adopting the old evaluator; it does not delete mapping
or execution history.

`PreCommitRequirements::Evaluate` executes the resolved checks in the agent
container after the agent commits but before branch push/PR creation. Warn-mode
checks surface feedback without blocking; block/auto-fix checks can stop the
run from proceeding. Mutation-test requirements route through the current
mutation results reader so surviving mutations become structured quality
feedback instead of opaque stdout.

Review goals report findings rather than deliver code. After the reviewer
returns, `RunAgentActivity` retains change detection and normal completion but
skips coding pre-commit evaluation and automatic commits. Checks deliberately
run by the reviewer are unaffected. Coding goals retain their configured
checks, failure policies and commit processing (QUALITY-LOOPS-011).

### Warden security scan

The `security_scan` check type backs a dedicated, mutation-testing-style
settings surface for warden: a project fieldset manages a single requirement
named `warden_scan` (hidden in the generic requirement list), defaulting to
`failure_behavior: "warn"` and `PreCommitRequirement::WARDEN_DEFAULT_COMMAND`
(`warden-scan`, the wrapper vendored into the agent image per
`container-runtime`). The command is self-contained — the wrapper resolves the
scan range and the effective `warden.toml` inside the container — so
`Evaluate#resolve_command` keeps no `security_scan` special-casing and other
`security_scan` requirements (e.g. Brakeman) continue to run verbatim. Warden's
analysis is model-backed, so a missing provider key surfaces as a loud
warn-mode failure rather than a false clean pass; accounts that need blocking
behavior switch the requirement to `block` explicitly.

## Container Hook Installation

Reinstallation refreshes hooks identified by Paid's ownership header, so reused
workspaces do not retain obsolete full-suite commands. Write and chmod a
replacement beside the hook before atomically moving it into place; a failure
keeps the previous hook intact and stops agent preparation, preventing execution
with obsolete commands. Repository-owned hooks remain untouched.

`Containers::QualityHooks` installs the git-hook commands that provide
immediate backpressure inside the agent container. It derives lint commands
from the detected project language and resolves the mutation command
from the effective pre-commit requirements.

For DB-dependent languages such as Ruby, when a configured database service
lacks successful provisioning evidence for the run, focused database-dependent
tests remain unavailable and mutation hooks are replaced with no-ops. This avoids an
inescapable commit loop where hooks reject every commit for infrastructure the
agent cannot provision mid-run. A run whose plan has no external database
service keeps its focused verification commands so repository-local backends such
as SQLite stay verifiable (POLYGLOT-TEST-014). Each replacement is recorded on
the run as a
`not_executed` check with reason `database_service_provisioning_unavailable`; it is never
treated as a passing test or mutation result, and does not relax a separately
required policy.

### Mutation results from container workspaces

A scheduled sweep provisions the project's services and checks out the default
branch in the isolated container. A local checkout path is not necessarily
visible to Docker. The sweep uses the Git credential helper only during
network Git operations. Its test environment receives neither the run token
nor subscription credentials. Direct provisioning owns the restricted network
and firewall setup. The sweep must not bypass that policy for dependencies. For Bundler recipes,
check the locked Mutant dependency and prepare the frozen bundle before running
the configured command. Never change the project's lockfile to satisfy a sweep.

The runtime owns the locked dependencies. A Bundler recipe checks the configured
bundle, the image's system gems and the standard image bundle before installing
from a local cache. The mutation command uses the same frozen bundle that passed
the dependency check. The container reports only a fixed selection, never a
path supplied by the checkout. A prepared dependency image can supply the bundle.
The restricted firewall leaves no package-registry route. Bundler can still
attempt Git fetches with `--local`, so preparation permits only local Git
transports. A sweep whose runtime cannot supply the locked gems is an unmet
runtime prerequisite, not a mutation
result: it fails with the dependency stage and exit status recorded, and it
never produces a score.

Read the new report while the workspace is still available. A short bounded
wait handles an exec returning before the timestamped YAML file is visible.
Retry an empty successful read once within that budget, without rerunning
the mutation command. Limit reads to regular files under the results directory
and retain only validated counts and the checked revision for scoring. A
nonzero exit with surviving mutants can still represent a completed sweep.
Missing results, zero mutations, execution errors and inconsistent counts
cannot establish a score. The scheduled sweep and the pre-commit evaluator
apply one shared rule set, so they cannot disagree about a scoreable report.
Preserve the failure stage and exit status.

The pre-commit evaluator records the same evidence for container workspaces
before teardown. Contradictory reports and failures clear prior evidence.
A container execution that fails still carries the surviving-mutation feedback
of a host-bound report; a container workspace path never reads a host-side
report.
Configured environment assignments preserve their literal values. Later quality collection uses that evidence instead of
looking for the container's /workspace on the control plane.

## Quality-Gate Admission

`Activities::CheckQualityGateActivity` is the automatic-run admission gate. It
evaluates a rolling window of recent automated `QualityMetric` records against
the project's effective gate settings and any enabled `QualityThreshold`
records scoped to that project (see "Unified Quality Thresholds" below).

Current bypass rules are deliberate:

- manual runs bypass the gate
- priority-labeled issue/PR work bypasses the gate
- explicit caller bypass also wins

When enough recent data exists and no bypass applies, the activity blocks
automatic work only when the rolling averages breach the configured thresholds.
The result is recorded into `WorkflowState` for workflow-level observability.

## Unified Quality Thresholds

`QualityThreshold` is a single account/project-scoped model that backs two
related but distinct features (issue #3514 merged the formerly separate
`QualityGateThreshold` model into it):

- **Goal-scoped defaults** — records keyed by `(metric_type, goal_type)` that
  drive `QualityThreshold.effective_for`/`.configurable_for`, consumed by
  `QualityPause::Check` (auto-pause/recovery), the quality dashboard's
  threshold-editing table, prompt-evolution sampling, and trend analysis.
- **Project-scoped gate thresholds** — records keyed by `(metric_type,
  goal_type: "all")`, using the reserved `QualityThreshold::ALL_GOALS`
  sentinel to mean "regardless of the triggering run's goal". These support
  an optional `max_value` ceiling and a `severity` (`info`/`warning`/
  `critical`), and are consumed only by `QualityMetrics::EvaluateGate`
  (nightly mutation-sweep breach/recovery events, recorded as
  `QualityGateEvent`) and `Activities::CheckQualityGateActivity#threshold_breaches`
  (the per-run admission gate).

The two families never overlap: `QualityThreshold.account_thresholds`/
`.project_thresholds` (the private query helpers behind `effective_for` and
`configurable_for`) explicitly exclude `goal_type: "all"` rows, so gate
thresholds cannot leak into the goal-scoped default/override system, and
`goal_type: "all"` is never generated by the built-in default/supported
definitions. Gate thresholds have no dedicated controller or route today —
they are managed directly (console/seed/spec) the same way the legacy
`QualityGateThreshold` model was.

Because `gate_status` in `QualityMetrics::DashboardStats` builds its list from
`effective_for`, it never includes `goal_type: "all"` gate thresholds — the
same as before this merge, when `gate_status` never queried
`QualityGateThreshold` at all. Despite the shared "gate" name, the dashboard's
`gate_status` widget reports the goal-scoped auto-pause thresholds consumed by
`QualityPause::Check` (`QualityPauseEvent` history), not the project-scoped
admission gate consumed by `QualityMetrics::EvaluateGate` and
`Activities::CheckQualityGateActivity` (`QualityGateEvent` history). These
remain two distinct features that happen to share vocabulary.

## Review-Bot Trigger Parsing

Review-bot follow-up work is driven by a shared trigger payload parser:
`Automation::ReviewBotTrigger#review_bot_reviewers_from`. It prefers the
ordered `request_logins` array and falls back to the legacy single
`request_login` field so in-flight histories and replayed workflows continue to
produce the same reviewer chain during the schema transition.

## What this is not

- **Not the superseded `QualityConfiguratorService` design.** Current quality
  configuration is record-based (`PreCommitRequirement`), not generated files.
- **Not a generic structured parser for every test framework.** Current
  structured feedback is targeted where it ships today, notably mutation-test
  results.
- **Not Paid's own repo scan coverage.** The host pre-commit secret scan and
  CI workflow scan are intentionally documented in their sibling intent
  segments to avoid duplication.

## Style-guide version statistics

Quality collection aggregates scored automated metrics for all versions exposed
to the completed run in one grouped query. It preserves the existing scoreable
run and tenant filters, distinct run counts, metric-weighted averages and
four-decimal rounding. An exposed version without eligible rows resets to zero
uses and a null average; versions not exposed to the run are not updated.
