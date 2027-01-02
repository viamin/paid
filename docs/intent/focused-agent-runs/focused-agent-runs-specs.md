# EARS Specs: Focused Agent Runs

> Testable claims for single-problem-per-run scoping of PR follow-up work
> (RDR-031). Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code (`grep -r FOCUSED-RUN-001`).

## Focus field and validation

- [x] **FOCUSED-RUN-001** — The system SHALL persist a non-null `focus`
  column on `agent_runs` defaulting to `"general"`, validated against the
  fixed set `general, ci_fix, review_feedback, merge_conflict, conversation,
  performance_regression, issue_implementation, label_action`, so every run resolves to a defined
  focus and legacy/all-in-one runs behave exactly as before.
  *Code:* `AgentRun::FOCUSES`, `AgentRun` focus validation, `AgentRun#focused?`.
  *Test:* `spec/models/agent_run_spec.rb`.

## Scanner focus resolution

- [x] **FOCUSED-RUN-002** — When the PR scanner collects triggers for a run,
  the system SHALL resolve a single focus by mapping each trigger type to a
  focus (`TRIGGER_TO_FOCUS`) and selecting the highest-priority focus
  present per `FOCUS_PRIORITY` (`merge_conflict > ci_fix > review_feedback >
  conversation > issue_implementation > label_action`), falling back to
  `general` when no mapped trigger is present.
  *Code:* `ScanPaidPrsActivity#resolve_focus`, `ScanPaidPrsActivity#focus_for`,
  `ScanPaidPrsActivity::FOCUS_PRIORITY`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_focus_resolution_spec.rb`.

## Focused prompt scoping

- [x] **FOCUSED-RUN-003** — When a run is focused (non-`general`), the PR
  prompt builder SHALL include only the section for that focus except as
  defined in FOCUSED-RUN-019, collapse the
  priority list to the single scoped task, and append an "Other Issues
  (Deferred)" section instructing the agent to ignore fix-forward for the
  other present problem classes; `general` and `label_action` runs SHALL
  include all applicable sections unchanged.
  A `performance_regression` run's section SHALL be built from the regression
  evidence persisted on the run (route, comparison metric, baseline and current
  values, sample spread) rather than from live measurement.
  *Code:* `Prompts::BuildForPr#focused?`, `#include_section?`,
  `#scoped_section_for_focus`, `#focused_priority_list`,
  `#other_issues_section`, `#deferred_issue_descriptions`.
  *Test:* `spec/services/prompts/build_for_pr_spec.rb`.

- [x] **FOCUSED-RUN-023** — When the normal PR scanner admits a current-head
  `ci_fix` repair for a failed check, the existing repair agent SHALL receive
  the current head, bounded check identity/evidence, and the exact provider
  verification command when available, or the failing check's own workflow
  commands derived from the repository's CI workflow file at that head, or a
  labeled repository test-command fallback that instructs the agent to recover
  the exact workflow command before claiming verification. The prompt SHALL
  require the agent to distinguish a repository defect from an unavailable
  environment, preserve required checks and coverage, and rerun the intended
  command. A missing log SHALL remain incomplete evidence rather than a
  repository defect, and a check that could not start or produced no evidence
  SHALL receive the bounded repository-or-environment diagnosis.
  *Code:* `ScanPaidPrsActivity#ci_failure_triggers`,
  `QueueAgentRunActivity`, `Prompts::BuildForPr#ci_failures_section`,
  `Prompts::BuildForPr#ci_repair_packet`, `Ci::FailureContext#setup_failure?`,
  `Ci::WorkflowCommands`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/temporal/activities/queue_agent_run_activity_spec.rb`,
  `spec/services/prompts/build_for_pr_spec.rb`,
  `spec/services/ci/failure_context_spec.rb`,
  `spec/services/ci/workflow_commands_spec.rb`.

- [x] **FOCUSED-RUN-019** — When a project enables paired PR repairs and an
  automatic CI or review repair has a single trusted inline finding and
  a failing diagnostic at the same file and line on its admitted head, the
  prompt SHALL ask the agent to verify a shared cause and supply separate
  evidence for each outcome even with custom templates. Check names and
  truncated or conflicting diagnostics SHALL NOT establish a match.
  The preparation phase SHALL record the check
  and thread identities and head. Missing, stale, ambiguous or conflicting
  evidence SHALL retain the original scope. Technical acceptance follow-ups
  SHALL remain separate. A pilot CI repair that omits review feedback SHALL
  hand no threads to assessment. Deferred summaries SHALL use check status
  without fetching logs or workflow files. CI and review gates SHALL
  independently verify their outcomes. Paired review assessment SHALL
  require the captured trusted thread version and the run's resulting
  head (the admitted head for no changes). When GitHub clears the current
  line after a repair, assessment SHALL accept the original line only
  if it reproduces the captured finding and trusted thread version.
  No-change paired CI runs
  SHALL use the same bounded review recovery as review runs.
  *Code:* `Prompts::BuildForPr`, `Activities::PreparePrPromptActivity`,
  `ReviewThreads::FollowupAssessment`.
  *Test:* `spec/temporal/activities/prepare_pr_prompt_activity_spec.rb`,
  `spec/temporal/activities/assess_followup_review_threads_activity_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

## Focus-scoped quality scoring

- [x] **FOCUSED-RUN-004** — When computing a run's composite quality score,
  the system SHALL select weights from `QualityMetric::FOCUS_WEIGHTS` by the
  run's focus for non-`general` focuses, and SHALL fall back to the general
  composite weights for `general`, so a focused run is judged against the
  metric for its actual task.
  *Code:* `QualityMetric::FOCUS_WEIGHTS`, `QualityMetric.weights_for`.
  *Test:* `spec/models/quality_metric_spec.rb`,
  `spec/services/quality_metrics/calculate_composite_score_spec.rb`.

## focus_resolved attribution

- [x] **FOCUSED-RUN-005** — On the scan cycle after a focused run completes,
  the system SHALL write a `focus_resolved` score (1.0 resolved / 0.0 not)
  back to that run's automated `QualityMetric` by re-checking the current PR
  state for its focus — for a `performance_regression` run, whether the page
  load finding it was queued for has resolved — deferring (no write) while CI
  checks for a `ci_fix` run are still pending, and SHALL recompute the composite score with the
  focus-specific weights once the value lands.
  *Code:* `ScanPaidPrsActivity#record_focus_resolution`,
  `#focus_resolution_scores`, `#focus_resolution_pending?`,
  `ScanPaidPrsActivity::FOCUS_RESOLUTION_ATTRIBUTION_FOCUSES`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_focus_resolution_spec.rb`.

## Conversation feedback consumption

- [x] **FOCUSED-RUN-016** — When an actor authorized to manage a project
  explicitly records a trusted, non-Paid-status PR comment as an operator
  acceptance report, Paid SHALL fetch and bind the project/PR, actor, exact
  comment identity and body digest, current head revision, environment,
  results, and unrun capabilities in the existing account activity audit trail
  without creating an `AgentRun`, changing a feedback watermark, or consuming
  a repair allowance. The normal PR scanner SHALL suppress only that exact
  current receipt; a stale revision, replay with changed body, untrusted or
  status comment, and adjacent later actionable comment SHALL retain normal
  admission. The recorder SHALL select report-only purpose explicitly and
  SHALL NOT infer it from prose. Unavailable current revision data SHALL prevent
  receipt creation and defer automatic conversation admission without acknowledging
  the comments. Prepared prompts SHALL NOT present matching reports as coding
  instructions; retained report context SHALL be identified as evidence while
  preserving genuine requests and normal queue deduplication.
  *Code:* `PullRequests::RecordOperatorAcceptanceReport`,
  `Tools::RecordOperatorAcceptanceReport`,
  `ScanPaidPrsActivity`, `Prompts::BuildForPr`.
  *Test:* `spec/services/pull_requests/record_operator_acceptance_report_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_conversation_feedback_spec.rb`.

- [x] **FOCUSED-RUN-010** — When a `create_pr` run on an existing PR
  completes or terminates `no_output` with the `no_changes` reason, the PR
  scanner SHALL use a cutoff immediately before the start second of the newest
  successful prompt preparation across
  eligible terminal runs as the conversation-comment cutoff, so comments
  arriving after preparation remain actionable even when they precede run
  completion. Only legacy runs without any recorded prompt preparation may
  use a cutoff immediately before their completion second; same-second provider timestamps
  SHALL remain actionable when ordering is ambiguous. Failed or post-completion preparation SHALL NOT
  acknowledge feedback. Eligibility requires a focus that includes the conversation section (the
  `conversation` focus, plus the unscoped `general` and `label_action`
  focuses that include every applicable section). A completed or no-change
  run with any other focus, failed or unfinished runs, and runs from other PRs
  or other projects SHALL NOT consume comments. Comments newer than an
  applicable cutoff SHALL remain actionable; review-thread,
  changes-requested, review-bot, CI, policy, and budget gating SHALL keep
  deriving their cutoffs from completed runs only.
  *Code:* `ScanPaidPrsActivity#check_conversation_comments`,
  `ScanPaidPrsActivity#conversation_feedback_cutoff`,
  `ScanPaidPrsActivity#conversation_scope_runs`,
  `ScanPaidPrsActivity#conversation_context_cutoff_sql`,
  `ScanPaidPrsActivity::CONVERSATION_SCOPE_FOCUSES`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_conversation_feedback_spec.rb`.

## Follow-up loop breaker

- [x] **FOCUSED-RUN-008** — When an existing implementation PR completes after
  a repair and its current named-base/head comparison has zero files, Paid SHALL
  re-read the named refs and refuse reconciliation if comparison evidence is
  unavailable or either ref moved. With no competing active owner, Paid SHALL
  record `already_represented` only when the current agent-harness
  source-closure assessment authorizes source acceptance; otherwise it SHALL
  record `withdrawn`, preserving the original source issue and existing PR for
  actionable repair. An empty comparison SHALL NOT itself claim source delivery,
  close the source issue, weaken normal gates, or create replacement work.
  Paid SHALL publish either result on the existing PR: it SHALL replace stale
  delivery and technical-outcome claims with the reconciliation outcome,
  normalize the source association to `Closes` only for `already_represented`
  (otherwise `Tracks`), and state the next action. For `withdrawn`, Paid SHALL
  first record a technical merge blocker bound to the compared head, owned by
  the source issue, with a release condition requiring the missing source
  acceptance to be completed. This publication SHALL NOT change labels. Paid
  SHALL re-check for a competing active owner immediately before recording
  either outcome and refuse reconciliation if one exists. When a later fresh
  named-base comparison is non-empty, Paid SHALL release a prior `withdrawn`
  blocker through the observed-head resolution path so the continued repair on
  that existing PR can proceed.
  *Code:* `PullRequests::EmptyRepairReconciliation`,
  `Activities::CompleteExistingPrRunActivity`.
  *Test:* `spec/services/pull_requests/empty_repair_reconciliation_spec.rb`,
  `spec/temporal/activities/complete_existing_pr_run_activity_spec.rb`.

- [x] **FOCUSED-RUN-006** — When PR scan lifecycle signals show a
  create-pr follow-up loop is stuck with no meaningful progress, the
  auto-continue strategy SHALL escalate instead of queueing another
  create-pr follow-up for the same unresolved review/CI/comment trigger,
  unless the ready-phase limits are temporarily suspended under
  `PR-ESCALATION-028`;
  pending review-run triggers SHALL still be allowed to proceed. Draft and
  restarted PRs SHALL also treat `max_draft_review_rounds` as a hard attempt
  cap: once `draft_review_count` reaches that configured limit, the scanner
  SHALL escalate instead of queueing another draft follow-up even if recent
  commits would otherwise reset the no-progress heuristic.
  *Code:* `Automation::Strategies::AutoContinue#escalation_candidate?`,
  `ScanPaidPrsActivity#draft_review_limit_reached?`.
  *Test:* `spec/services/automation/strategies/auto_continue_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **FOCUSED-RUN-007** — When automatic PR automation for one pull request
  has already consumed at least the project's `max_pr_auto_continue_tokens`
  and the project has no active suspension under `PR-ESCALATION-028`,
  the poll workflow SHALL skip queueing another automatic create-pr or review
  run for that PR and SHALL escalate the PR to the owner instead, even when an
  existing queued automatic PR run is still active. A bounded allowance granted
  by an owner dismissal is included in the effective limit; a timestamp-only
  legacy override is not. Clearing the resulting escalation is owned by
  `PR-ESCALATION-006` and the bounded override semantics by
  `PR-ESCALATION-007`.
  *Code:* `CheckQualityGateActivity#pr_auto_continue_token_limit_result`,
  `GitHubPollWorkflow#handle_quality_gate_block`,
  `ScanPaidPrsActivity#pr_auto_continue_token_limit_breach`,
  `Automation::Strategies::AutoContinue#evaluate`.
  *Test:* `spec/temporal/activities/check_quality_gate_activity_spec.rb`,
  `spec/temporal/workflows/git_hub_poll_workflow_spec.rb`,
  `spec/services/automation/strategies/auto_continue_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **FOCUSED-RUN-009** — When a project enables Paid Agent review, the
  system SHALL add `paid-code-reviewer[bot]` to that project's trusted GitHub
  username allowlist; when that enabled reviewer leaves unresolved PR review
  threads, the PR follow-up prompt SHALL include those review comments and
  SHALL return their thread IDs for the current follow-up's evidence. The PR review-thread path SHALL also
  accept GitHub's bare `paid-code-reviewer` app-author form only for configured
  review-thread feedback, without adding that bare login to the global comment
  allowlist.
  *Code:* `Project#ensure_paid_reviewer_bot_allowlisted`,
  `Prompts::BuildForPr#trusted_review_threads`,
  `Prompts::BuildForPr#unresolved_review_thread_ids`,
  `AgentExecutionWorkflow`.
  *Test:* `spec/models/project_spec.rb`,
  `spec/services/prompts/build_for_pr_spec.rb`.

- [x] **FOCUSED-RUN-013** — When the latest review from an allowlisted human
  or configured review bot is a nonblank `COMMENTED` standalone review body
  submitted after the completed-run cutoff, the PR scanner SHALL emit the
  existing `review_feedback` follow-up route even with no unresolved inline
  threads. A configured Paid Agent review whose body records its machine-readable
  clean verdict or configured review-bot summary matching the shared
  clean-review classifier SHALL NOT route a follow-up despite its nonblank
  `COMMENTED` state. An excluded author, an empty state, a superseded finding, or a review
  at or before that cutoff SHALL NOT route a follow-up. A configured bot's
  `COMMENTED` review with associated inline comments SHALL retain the existing
  thread lifecycle rather than emit standalone feedback. Unavailable inline
  comment state SHALL remain an incomplete review gate; only a known absence
  of associated comments SHALL admit that bot body as standalone. Existing review, merge,
  retry, and allowance decisions remain unchanged.
  *Code:* `ScanPaidPrsActivity#standalone_review_feedback_from_reviews`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **FOCUSED-RUN-011** — When an existing pull-request follow-up pushes a
  changed or rebase-only head, or reports no changes, Paid SHALL NOT resolve a
  captured review thread merely because the run completed, pushed, or reports
  that the feedback was already addressed. A thread remains actionable until a
  current-head, explicitly authorized, exact-thread-version-bound assessment supplies explicit
  supported rationale from evidence that includes the thread's original
  finding. Complete thread evidence SHALL be fetched within finite page,
  request, and evidence-size budgets, rejecting missing, repeated, or cyclic
  pagination cursors. Failed, unavailable, incomplete, malformed, stale,
  concurrently changed, over-budget, or no-op assessment cannot resolve it.
  Immutable comparison file lists SHALL be complete within their configured
  limit; a local cutoff or an unprovable upstream file-list limit SHALL refuse
  assessment. Required per-file path, status, blob identity, change counts and
  rename provenance SHALL be structurally valid before model authorization;
  status SHALL be a declared GitHub diff-entry status. Binary metadata does
  not require a textual patch. The bounded model evidence SHALL retain every
  compared file, sharing its patch budget through explicit excerpts. If all
  file metadata and bounded per-file evidence cannot fit, assessment SHALL
  remain unavailable before a model request. A thread omitted from the
  bounded prompt SHALL NOT be authorized.
  This does not prohibit a supported no-code disposition such as invalid,
  outdated, or already-fixed feedback.
  *Code:* `AgentExecutionWorkflow#execute`,
  `AssessFollowupReviewThreadsActivity`, `ResolveReviewThreadsActivity`,
  `GithubClient#detailed_compare_files`.
  *Test:* `spec/temporal/workflows/agent_execution_workflow_spec.rb`,
  `spec/services/github_client_spec.rb`,
  `spec/temporal/activities/assess_followup_review_threads_activity_spec.rb`,
  `spec/temporal/activities/resolve_review_threads_activity_spec.rb`,
  `spec/temporal/workflow_replay_fixtures_spec.rb`.

- [x] **FOCUSED-RUN-012** — When the latest review from a body-only-capable
  reviewer has inline comments but no unresolved review threads, Paid SHALL NOT
  admit another coding follow-up for those resolved comments, even when the
  review post-dates the last completed run. Paid SHALL keep a
  genuine top-level-only finding actionable, fail closed when review-comment
  data is unavailable, and SHALL NOT infer resolution from a changed related or
  unrelated file.
  *Code:* `ScanPaidPrsActivity#check_review_bot_status`,
  `Automation::Signals::PullRequestCollector#review_inline_comment_state`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **FOCUSED-RUN-013** — When review evidence fits the aggregate budget,
  Paid SHALL retain complete patches, including fixes beyond a per-file prefix.
  Otherwise Paid SHALL preserve every file's metadata and marked excerpts,
  allocating spare patch bytes first to paths named by captured findings.
  No evidence or prompt ceiling SHALL be increased or bypassed.
  *Code:* `AssessFollowupReviewThreadsActivity`.
  *Test:* `spec/temporal/activities/assess_followup_review_threads_activity_spec.rb`.

- [x] **FOCUSED-RUN-014** — A no-change PR follow-up SHALL persist pending
  reconciliation before terminal completion and record its assessment outcome,
  bounded reason, observed head and captured thread versions. Identical
  thread-only feedback at that head SHALL NOT admit another automatic coding
  run while reconciliation remains pending or unavailable, or an authorized
  resolution has not completed. After `no_supported_resolution`, Paid SHALL
  admit at most one focused automatic recovery per PR head and set of trusted
  thread versions, through normal queue and review limits. Prompt preparation
  SHALL recheck that scope before coding. The recovery SHALL inspect the checkout
  and relevant tests and report why a finding remains inconclusive. Verification
  MAY include bounded excerpts of reviewed files pinned to the assessed head
  within the existing prompt ceiling and SHALL retain the thread resolution checks.
  An inconclusive recovery SHALL post one status note for that recovery
  when PR summary comments are enabled and the head is still current.
  A clean bot review with open threads SHALL count as thread feedback alone.
  The scanner SHALL check the full thread versions before escalating at either
  follow-up limit. Parked feedback alone SHALL NOT trigger escalation.
  Changed feedback, including a moved or outdated thread anchor, and
  independent work SHALL retain normal admission. After an inconclusive
  assessment, a new head alone, with identical trusted thread versions, SHALL
  NOT re-admit thread-only coding; other assessment outcomes remain bound to
  their observed head. Explicit normal retries
  SHALL remain available without changing round, spend or allowance history.
  No assessment failure SHALL resolve a thread or waive a review gate.
  A current-head machine-readable clean verdict from `paid-code-reviewer` SHALL
  supersede only that reviewer's older unresolved threads for scanner admission;
  it SHALL NOT change their GitHub resolution state or waive another reviewer’s
  thread, a stale clean verdict, or unavailable review data.
  *Code:* `ReviewThreads::FollowupAssessment`, `PreparePrPromptActivity`,
  `MarkAgentRunCompleteActivity`, `AssessFollowupReviewThreadsActivity`,
  `ScanPaidPrsActivity`.
  *Tests:* `spec/services/review_threads/followup_assessment_spec.rb`,
  `spec/temporal/activities/assess_followup_review_threads_activity_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **FOCUSED-RUN-020** — When a no-change PR follow-up has unavailable
  GitHub evidence or a verification timeout and the captured head and trusted threads still match,
  Paid SHALL retry verification on that run at most three times with delays
  of one, five and fifteen minutes. It SHALL recheck authorization and scope
  using the scanner's activation and author-trust rules, including trusted
  feature labels and parent activation.
  It SHALL preserve review allowances and use the normal resolution checks. A stale,
  paused or superseded scope SHALL NOT authorize a resolution. For a complete
  comparison below the provider cutoff, Paid SHALL retain every file's
  metadata and prioritize reviewed paths within the existing prompt budgets.
  Incomplete comparisons SHALL remain blocked with a distinct reason.
  A diff budget failure SHALL receive at most one reassessment with the
  compact format within the same attempt allowance.
  When the selected unsuccessful provider attempt confirms a retryable OOM,
  Paid SHALL use the remaining attempts in the shared three-attempt allowance,
  making one request per claim to the first currently eligible fallback absent
  from the complete bounded history of attempted and claimed runners. If the
  recorded requests cannot identify every attempted runner, Paid SHALL leave
  verification blocked. Paid SHALL preserve the original diagnostics and claim
  each runner durably before dispatch.
  It SHALL recheck authorization and runner eligibility after gathering
  evidence and before sending the request. It SHALL NOT repeat a claim after a
  worker loss or duplicate delivery, and SHALL stop after the shared allowance,
  an ineligible failure or no eligible unused runner remains.
  A scan SHALL wait for the grace period before reporting a lost claim or
  pending request.
  Without an eligible alternative, Paid SHALL surface the stop in the Inbox.
  *Code:* `ReviewThreads::RetryVerificationJob`, `Automation::PullRequestScanPolicy`, `ScanPaidPrsActivity`,
  `AssessFollowupReviewThreadsActivity`.
  *Tests:* `spec/jobs/review_threads/retry_verification_job_spec.rb`,
  `spec/temporal/activities/assess_followup_review_threads_activity_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **FOCUSED-RUN-021** — When a pending assessment for a no-change PR
  follow-up outlives the assessment grace period and has no running workflow
  owner, Paid SHALL use the existing verification retry allowance for the
  captured head and trusted thread versions, including any remaining OOM
  retries after prior provider fallbacks. A running owner SHALL prevent a
  duplicate claim. When no automatic verification or focused follow-up
  remains for the unchanged scope, Paid SHALL link the original run and
  explicit retry action in the Inbox. Authorization alone SHALL NOT clear
  an alert while resolution is unconfirmed. The scanner SHALL retire alerts
  for superseded runs or changed feedback and SHALL NOT offer a retry of
  an older assessment over a newer coding run. A budget denial SHALL
  name the missing prerequisite before requesting another attempt.
  *Tests:* `spec/jobs/review_threads/retry_verification_job_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **FOCUSED-RUN-022** — When a ready PR has parked unchanged thread
  feedback, the scanner SHALL consider independent technical acceptance work
  under the existing head, checks, authorization and duplicate guards.
  The acceptance run SHALL exclude parked review instructions and thread
  identities from its prompt and resolution scope.
  Focused review instructions SHALL require regression evidence before
  changes. The verifier SHALL treat any bounded agent report as untrusted
  evidence and require current-head support for resolution. Only stdout
  reports naming a captured thread SHALL enter the verification prompt.
  An inconclusive focused recovery MAY use one different eligible verifier within the existing
  request and time limits. It SHALL leave unsupported findings unresolved.
  *Tests:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/services/prompts/build_for_pr_spec.rb`,
  `spec/temporal/activities/assess_followup_review_threads_activity_spec.rb`.
  *Code:* `Activities::ScanPaidPrsActivity`, `Prompts::BuildForPr`,
  `Activities::AssessFollowupReviewThreadsActivity`.

- [x] **FOCUSED-RUN-015** — When a follow-up assessment encounters an
  unsuccessful response without a permanent failure signal or a transient
  harness failure, Paid SHALL allow at most two text requests sharing the
  existing 120-second budget. When the owner enables fallback and the run
  permits it, the request SHALL use the owner's eligible runner order with
  at most half the shared budget per runner. A selected-only run or one
  without eligible alternatives SHALL retain its single-runner budget.
  Each request SHALL receive only the remaining
  allowance, retaining fractional seconds without rounding down or extending
  the shared deadline. Paid SHALL
  persist bounded request categories, exit codes and allowlisted attempt traces,
  including failures preceding success, without raw error or provider content.
  Typed authentication, configuration, rate-limit, billing and quota failures,
  explicit nonretryability, cancellation and invalid outcomes SHALL NOT
  retry. Inconclusive outcomes SHALL NOT retry except for the independent
  verifier in FOCUSED-RUN-022. Unknown unsuccessful responses SHALL retain their unknown
  classification. Cancellation SHALL propagate.
  Exhausted recovery SHALL retain the head/thread-bound technical stop;
  recovery SHALL NOT repeat coding, renew historical allowances or change
  workflow commands. Resolution SHALL retain its current-head evidence checks.
  *Code:* `AssessFollowupReviewThreadsActivity`, `ReviewThreads::FollowupAssessment`.
  *Tests:* `spec/temporal/activities/assess_followup_review_threads_activity_spec.rb`,
  `spec/services/review_threads/followup_assessment_spec.rb`.

- [x] **FOCUSED-RUN-017** — When a no-change existing-PR coding run has review
  reconciliation evidence, run lists and details SHALL display its outcome
  beside the recorded execution status. Only confirmed GitHub resolution
  receipts SHALL display resolved thread counts; assessment authorization alone
  SHALL NOT imply resolution. Receipt comparison SHALL use the same trusted-comment
  projection as assessment state; GitHub mutation freshness SHALL continue to use
  the complete raw thread versions. Same-head repeated calls SHALL retain confirmed
  resolutions. Pending, unavailable, inconclusive, partial and unconfirmed
  authorization SHALL remain distinguishable. Agent inspection SHALL expose the
  same outcome. Display SHALL NOT change run status, retry or merge authority.
  List queries SHALL retain that outcome without loading unrelated external
  metadata or execution payloads, and SHALL omit the assessment for runs that
  cannot display a reconciliation outcome.
  *Code:* `AgentRun`, `ReviewThreads::FollowupAssessment`, `ResolveReviewThreadsActivity`,
  `ApplicationHelper`, `Tools::GetAgentRun`.
  *Tests:* `spec/helpers/application_helper_agent_run_status_spec.rb`,
  `spec/requests/agent_runs_spec.rb`,
  `spec/models/agent_run_list_payload_spec.rb`,
  `spec/temporal/activities/resolve_review_threads_activity_spec.rb`,
  `spec/services/review_threads/followup_assessment_spec.rb`,
  `spec/mcp/tools/get_agent_run_spec.rb`.

- [x] **FOCUSED-RUN-018** — When an existing-PR coding run records
  `no_changes`, run detail, list, and authorized API projections SHALL present
  no Git changes separately from a recorded or missing agent answer and the
  existing review-thread verification state. A recorded answer SHALL derive
  from output preserved by any main-agent attempt, including a timed-out
  attempt; runs with no main-agent attempt SHALL remain unknown. The persisted
  status label SHALL remain visible beside the no-change fact. Confirmed
  follow-up resolution
  receipts MAY report their observed counts; authorization alone SHALL NOT
  imply a resolution. Missing assessment SHALL remain visible as not run, and
  unavailable, skipped, inconclusive, and unknown assessment state SHALL remain
  distinguishable. The projection SHALL reuse persisted runner-attempt and
  review-thread evidence only, without parsing agent prose or changing status,
  retry, admission, budget, hold, closure, or approval authority.
  *Code:* `ReviewThreads::FollowupAssessment`, `ApplicationHelper`,
  `Tools::GetAgentRun`, `Tools::ListAgentRuns`.
  *Tests:* `spec/services/review_threads/followup_assessment_spec.rb`,
  `spec/helpers/application_helper_agent_run_status_spec.rb`,
  `spec/views/agent_runs/review_reconciliation_display_spec.rb`,
  `spec/mcp/tools/get_agent_run_spec.rb`, `spec/mcp/tools/list_agent_runs_spec.rb`.
