# EARS Specs: No-Output Issue Handling

> Testable claims for issue-scoped runs that finish without producing a pull
> request or commit. Status markers:
> `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r NO-OUTPUT-ISSUE-001`).

## Human-visible parked outcomes

- [x] **NO-OUTPUT-ISSUE-001** — When an issue-scoped no-output run parks the
  issue in `paid_state: "recommend_close"` or `paid_state: "needs_input"`,
  the system SHALL attempt to post the matching marker-tagged GitHub
  explanation comment. If GitHub rejects that comment attempt after the issue
  state transition, the system SHALL durably record the failure on the
  `AgentRun` and surface a user-visible error summary outside the log stream,
  so the parked issue never exists with neither a human rationale nor a
  surfaced error.
  *Tests:* `spec/temporal/activities/handle_no_output_issue_run_activity_spec.rb`.
  *Code:* `app/temporal/activities/handle_no_output_issue_run_activity.rb`.

- [x] **NO-OUTPUT-ISSUE-002** — When the no-output handler is retried after a
  successful explanation comment already exists, the system SHALL detect the
  marker, SHALL NOT post a duplicate comment, and SHALL clear any previously
  recorded explanation-comment failure for that run.
  *Tests:* `spec/temporal/activities/handle_no_output_issue_run_activity_spec.rb`.
  *Code:* `app/temporal/activities/handle_no_output_issue_run_activity.rb`.

## Goal-aware classification for no-code-required completions

- [x] **NO-OUTPUT-ISSUE-003** — When an issue-scoped no-output run's agent
  output contains a `<!-- paid:no-code-required -->` declaration marker with a
  non-blank rationale fenced between `<!-- no-code-required-rationale-start
  -->` and `<!-- no-code-required-rationale-end -->`, the system SHALL
  classify the outcome as `no_code_required` — distinct from `recommend_close`
  — SHALL transition the issue to `paid_state: "completed"`, and SHALL post a
  marker-tagged GitHub comment surfacing the declared rationale for a human.
  This lets an umbrella, verification, or audit issue whose successful
  closeout requires no code change (e.g. #3441) complete honestly instead of
  being parked as `recommend_close`.
  *Tests:* `spec/temporal/activities/handle_no_output_issue_run_activity_spec.rb`.
  *Code:* `app/temporal/activities/handle_no_output_issue_run_activity.rb`.

- [x] **NO-OUTPUT-ISSUE-004** — When an issue-scoped no-output run's agent
  output contains no no-code-required declaration marker, or the marker is
  present without a non-blank rationale block, the system SHALL classify the
  outcome using the existing `provider_error` / `infrastructure_error` /
  `needs_input` / `recommend_close` heuristics unchanged.
  *Tests:* `spec/temporal/activities/handle_no_output_issue_run_activity_spec.rb`.
  *Code:* `app/temporal/activities/handle_no_output_issue_run_activity.rb`.

- [x] **NO-OUTPUT-ISSUE-005** — While classifying an issue-scoped no-output
  run, the system SHALL search for the no-code-required declaration across the
  same most-recent output window used for error classification, independently
  of the smaller output excerpt quoted in the GitHub comment, so a verbose run
  that emits the declaration outside the excerpt window is still classified
  `no_code_required`.
  *Tests:* `spec/temporal/activities/handle_no_output_issue_run_activity_spec.rb`.
  *Code:* `app/temporal/activities/handle_no_output_issue_run_activity.rb`.

- [x] **NO-OUTPUT-ISSUE-006** — When a `no_code_required` outcome transitions
  an issue to `paid_state: "completed"`, the system SHALL also stamp
  `no_code_required_at` on the issue, permanently excluding it from Auto-Pick's
  completed-issue recovery path (see AUTO-PICK-QUEUE-004) so the agent's
  terminal declaration does not loop the issue back into the queue. An epic
  umbrella may re-enter only through AUTO-PICK-QUEUE-010 after newly linked
  required work resolves.
  *Tests:* `spec/temporal/activities/handle_no_output_issue_run_activity_spec.rb`.
  *Code:* `app/temporal/activities/handle_no_output_issue_run_activity.rb`.

- [x] **NO-OUTPUT-ISSUE-008** — When an issue-scoped run has `iterations: 0`,
  the no-output classifier SHALL derive observable main-agent work from a
  successful or timed-out persisted `main_agent` runner attempt with nonzero recorded
  output, excluding smoke preflight and post-run commands. It SHALL permit that
  work to reach
  `recommend_close` or a valid `no_code_required` declaration, while explicit
  provider and infrastructure failure signals retain precedence subject to
  NO-OUTPUT-ISSUE-013 attribution, and a smoke-only run remains an
  infrastructure failure.
  *Tests:* `spec/temporal/activities/handle_no_output_issue_run_activity_spec.rb`.
  *Code:* `app/models/agent_run.rb`,
  `app/temporal/activities/handle_no_output_issue_run_activity.rb`.

- [x] **NO-OUTPUT-ISSUE-009** — When two automatic `create_pr` runs for the
  same issue and current closeout-evidence and intent revisions complete as
  `recommend_close` or an authorized `continue` without a pull request or
  result commit, the system SHALL
  hold further automatic implementation admission and dequeue for that
  revision pair using the recorded run facts, SHALL retain the bounded run IDs
  and an operator next action in diagnostics, and SHALL release the hold only
  after relevant evidence or intent changes or an authorized explicit retry,
  whose replacement run SHALL retain a release fact bound to the current
  evidence and intent revisions even when it produces no delivery artifact.
  A single no-progress outcome SHALL not hold the issue, delivery progress
  SHALL reset the sequence, and provider or transport failures SHALL continue
  through their typed retry policy.
  *Tests:* `spec/services/issues/no_progress_create_pr_hold_spec.rb`,
  `spec/requests/agent_runs_spec.rb`,
  `spec/services/automation/strategies/auto_pick/default_candidate_source_spec.rb`,
  `spec/services/dashboard/eligibility_breakdown_spec.rb`,
  `spec/requests/dashboard_spec.rb`.
  *Code:* `app/services/issues/no_progress_create_pr_hold.rb`,
  `app/controllers/projects/agent_runs_controller.rb`,
  `app/temporal/activities/handle_no_output_issue_run_activity.rb`,
  `app/services/automation/strategies/auto_pick/default_candidate_source.rb`,
  `app/services/dashboard/held_work_details.rb`,
  `app/views/dashboard/_eligibility_breakdown.html.erb`.

- [x] **NO-OUTPUT-ISSUE-010** — When an issue-scoped `create_pr` run produces
  no pull request or result commit but its observable main-agent output proposes
  remaining implementation, design work, or an approval/decision required to
  continue, the system SHALL obtain a schema-validated semantic disposition
  through `agent_harness`. When a human decision is required, it SHALL park the
  issue as `needs_input`, retain the disposition and exact next action on the
  run, and show that action in the GitHub explanation and Inbox queue/detail.
  When the canonical effective policy independently proves that coding is
  already authorized and no human decision is missing, it SHALL preserve the
  issue's eligibility for that existing continuation. It SHALL NOT recommend
  closing the issue or create or enlarge continuation authorization from agent
  output. A disposition that is absent,
  malformed, or unavailable SHALL fail closed to the same actionable park.
  *Tests:* `spec/services/llm/assess_no_output_disposition_spec.rb`,
  `spec/temporal/activities/handle_no_output_issue_run_activity_spec.rb`.
  *Code:* `app/services/llm/assess_no_output_disposition.rb`,
  `app/temporal/activities/handle_no_output_issue_run_activity.rb`.

- [x] **NO-OUTPUT-ISSUE-012** — When durable no-output evidence identifies
  delivered work, an existing owner, or an external prerequisite, the system
  SHALL obtain and persist a schema-validated disposition through
  `agent_harness`, bound to a digest of the assessed issue intent, bounded run
  evidence that excludes Paid-owned label and comment churn. Delivered work SHALL
  reconcile to the existing acceptance/closure path without asserting that
  agent prose, a pull request, or a merge itself proves acceptance. Existing
  owners and external prerequisites SHALL surface a blocking Inbox remediation
  item naming the prerequisite and release condition, without creating a
  clarifying question or retry invitation. Changed semantic inputs SHALL be
  reassessed; pauses, human holds, retry limits, and active ownership SHALL
  remain authoritative.
  Reconciliation SHALL remove stale no-output questions and their Paid-owned
  label when replacing them with delivered or technically blocked work, including
  delivered work that remains paused. Existing and fresh human-review holds,
  reasons and questions SHALL be preserved across every no-output outcome,
  including unavailable or genuine-question assessments, provider and
  infrastructure failures, and explicit no-code declarations. A failed run
  SHALL retain its failure status without replacing that held issue state.
  A validated non-blocked reassessment SHALL resolve only the previous no-output
  technical notification; unavailable assessments and provider failures SHALL
  retain that notice. Disposition provenance and notification reconciliation
  SHALL remain correct across activity retries.
  *Tests:* `spec/services/llm/assess_no_output_disposition_spec.rb`,
  `spec/temporal/activities/handle_no_output_issue_run_activity_spec.rb`,
  `spec/requests/api/v1/inbox_spec.rb`.
  *Code:* `app/services/llm/assess_no_output_disposition.rb`,
  `app/temporal/activities/handle_no_output_issue_run_activity.rb`.

- [x] **NO-OUTPUT-ISSUE-011** — When a schema-validated no-output disposition
  states `recommend_close`, the system SHALL preserve the existing
  recommend-close state, label, explanation, replay deduplication, and
  no-progress accounting. Explicit no-code-required declarations and typed
  provider or infrastructure failures SHALL retain their existing precedence.
  *Tests:* `spec/temporal/activities/handle_no_output_issue_run_activity_spec.rb`.
  *Code:* `app/temporal/activities/handle_no_output_issue_run_activity.rb`.

## PR-producing partial closeouts

- [x] **NO-OUTPUT-ISSUE-007** — When a PR-producing run leaves an approved
  acceptance criterion unmet, the system SHALL use an agent-harness structured
  assessment and SHALL reconcile every gap to an existing open owner, a
  source-retained gap when the source itself owns the remaining work, a
  replay-safe focused follow-up with an explicit local and GitHub-visible
  dependency, or a blocking Inbox prerequisite for an authorized operator
  that states the gap's exact next step; an assessment whose human gap omits
  a nonblank next step SHALL be rejected before reconciliation persists it,
  so a retry regenerates the assessment instead of publishing a generic
  prerequisite. Both API and CLI requests SHALL explicitly supply the JSON
  response contract. Assessments SHALL allow 60 seconds for runner startup and
  generation within the enclosing activity's 120-second budget, leaving time
  for timeout cleanup and reconciliation.
  Malformed JSON SHALL fail closed without logging response excerpts.
  Unsuccessful transport responses SHALL surface a bounded, secret-redacted
  transport diagnostic distinct from invalid assessment data.
  The bounded owner list SHALL prioritize linked open issues and then recent
  eligible open issues, excluding issues whose dependency path already reaches
  the source. A
  source-retained gap SHALL keep the issue incomplete
  without creating another issue or a self-dependency. A closed historical
  issue or an untrusted author SHALL NOT satisfy ownership.
  GitHub failures SHALL retain durable retry state on the run. The
  reconciliation SHALL run before the parent issue is completed; while any
  gap remains outstanding, the parent SHALL stay incomplete, SHALL be
  dependency-blocked when an open owner is linked, and SHALL still receive the run's PR-link evidence as a
  comment on the parent issue (idempotent across retries), and SHALL NOT be
  transitioned to `paid_state: "completed"` by the run's closeout path.
  Once the partial PR is no longer open and any recorded gap-owner
  dependencies are satisfied, and the latest PR-producing run carries a
  current acceptance assessment, Auto-Pick SHALL re-admit the parent
  through a partial-closeout re-audit exception to the permanent merged-PR
  guard, keyed on the issue's latest PR-producing run; a later gap-free
  closeout SHALL restore the guard. An absent or stale assessment —
  including a legacy gaps-only assessment with no revision metadata, stale
  by the same rule as `PartialCloseouts::Assessment#stale?` — SHALL defer
  re-admission to the bounded report-only acceptance-audit refresh instead
  of admitting another ordinary implementation run.
  *Tests:* `spec/services/partial_closeouts/reconcile_spec.rb`,
  `spec/services/llm/analyze_partial_closeout_spec.rb`,
  `spec/temporal/activities/reconcile_partial_closeout_activity_spec.rb`,
  `spec/temporal/activities/post_partial_closeout_evidence_activity_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_spec.rb`,
  `spec/services/automation/strategies/auto_pick/default_candidate_source_spec.rb`.
  *Code:* `app/services/partial_closeouts/reconcile.rb`,
  `app/services/llm/analyze_partial_closeout.rb`,
  `app/temporal/activities/reconcile_partial_closeout_activity.rb`,
  `app/temporal/activities/post_partial_closeout_evidence_activity.rb`,
  `app/temporal/workflows/agent_execution_workflow.rb`,
  `app/services/automation/strategies/auto_pick/default_candidate_source.rb`.

## Terminal failure attribution

- [x] **NO-OUTPUT-ISSUE-013** — When terminal-error text occurs after observable
  main-agent work, the system SHALL scope candidate diagnostics to the latest
  platform-recorded runner start, falling back to the run start for historic
  records, and obtain a schema-validated assessment through `agent_harness`.
  Quoted code, fixtures, earlier attempts and recovered errors SHALL NOT alone
  cause infrastructure failure. A confirmed disk or permission failure SHALL
  fail the run and preserve human holds, with its kind, stream and candidate
  log reference retained and displayed instead of an unrelated output summary.
  The assessment SHALL reference a candidate log belonging to this attempt;
  invalid or unavailable results SHALL park for explicit inspection and retain
  existing technical-block notices. Identical evidence SHALL reuse its verdict on retries; changed evidence SHALL be
  reassessed. Inconclusive or incomplete evidence SHALL park without treating
  a missing diagnosis as proof of no failure. Candidate and excerpt budgets
  SHALL NOT silently exclude evidence; unsupported failure-kind citations
  SHALL be rejected. The system SHALL revalidate the captured evidence before
  applying a result, preserve a newer execution and its resources through a
  replay-compatible workflow boundary, and converge concurrent identical-evidence
  callbacks on the first validated verdict. Cancellation of the same execution
  SHALL retain cleanup without permitting stale state updates. SDK cancellation
  SHALL propagate; assessor authentication and configuration failures SHALL
  retain distinct secret-free diagnostics and prerequisite recovery actions.
  Unresolved attribution SHALL record failed post-processing, park the issue,
  and reserve eligible uninspected workspace data through the existing finite
  retention policy without extending its deadline. No verdict SHALL
  create continuation, retry or spending authority.
  *Tests:* `spec/temporal/activities/handle_no_output_issue_run_activity_spec.rb`,
  `spec/services/llm/assess_terminal_failure_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_spec.rb`.
  *Code:* `app/temporal/activities/handle_no_output_issue_run_activity.rb`,
  `app/services/llm/assess_terminal_failure.rb`,
  `app/temporal/workflows/agent_execution_workflow.rb`.

- [x] **NO-OUTPUT-ISSUE-014** — When a source-issue implementation succeeds
  after runner fallback, delivery detection SHALL compare against the original
  run base (or first captured head if the base is unavailable), not the latest
  attempt's starting head. Work committed by an earlier attempt SHALL enter
  existing publication and PR-discovery processing even when the successful
  attempt leaves a clean workspace. Existing-PR repair SHALL retain its own
  baseline, and delivery detection SHALL NOT establish acceptance or readiness.
  *Tests:* `spec/temporal/activities/run_agent_activity_spec.rb`.
  *Code:* `app/temporal/activities/run_agent_activity.rb`.
