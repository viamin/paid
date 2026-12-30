# EARS Specs: PR Escalation Recovery

> Testable claims for how a stopped pull request is held, surfaced, and
> cleared. Status markers: `[x]` implemented · `[ ]` active gap · `[D]`
> deferred. Each ID is a grep target across specs, tests, and code
> (`grep -r PR-ESCALATION-001`).

## The escalated phase is the hold

- [x] **PR-ESCALATION-001** — While a pull request's review phase is
  `escalated`, the PR scan SHALL detect only recovery conditions (escalation
  cleared, owner approval that unblocks auto-merge) and SHALL NOT collect CI,
  review-thread, merge-conflict, or conversation triggers, nor queue any
  follow-up run for that pull request, including on the skip-unchanged
  merge-conflict rescan path.
  *Code:* `ScanPaidPrsActivity#scan_escalated_pr`,
  `ScanPaidPrsActivity#merge_conflict_rescan_needed?`,
  `Automation::Strategies::AutoContinue#evaluate`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **PR-ESCALATION-002** — The system SHALL represent the escalation hold
  solely as the `escalated` review phase, and SHALL NOT set the operator's
  per-PR auto-continue pause when escalating a pull request.
  *Code:* `MarkEscalatedActivity#execute`.
  *Test:* `spec/temporal/activities/mark_escalated_activity_spec.rb`.

- [x] **PR-ESCALATION-003** — The PR scan source SHALL exclude a pull request
  from scanning only while the operator's per-PR auto-continue pause is set, so
  that a pull request stopped by the system stays visible to the scan that
  detects its recovery.
  *Code:* `Issue.auto_continue_active`, `ScanPaidPrsActivity#find_paid_prs`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/models/issue_spec.rb`.

- [x] **PR-ESCALATION-004** — When a pull request is escalated, the system
  SHALL leave automatic runs already queued for that pull request in the queue.
  *Code:* `MarkEscalatedActivity#execute`.
  *Test:* `spec/temporal/activities/mark_escalated_activity_spec.rb`.

## Applying a delayed escalation

- [x] **PR-ESCALATION-034** — When a token-cap escalation decision is applied,
  the system SHALL recompute the pull request's recorded automatic-run usage
  and its effective per-PR token limit — including any owner-granted
  allowance and the project's suspension state — and SHALL NOT restore the
  escalated phase, the `paid-escalated` label, or publish an escalation
  comment when the recorded usage no longer reaches that effective limit.
  Every escalation SHALL be applied under the pull request's row lock and
  SHALL be refused when the pull request left the phase the decision was made
  against, so that a delayed decision cannot undo an owner action. Database
  locks SHALL NOT be held across remote calls. A refusal SHALL preserve the
  owner's decision, the granted allowance, and the recorded usage, and SHALL
  record the escalation as a no-op.
  *Code:* `MarkEscalatedActivity#apply_escalation`,
  `MarkEscalatedActivity#token_limit_holds?`,
  `PullRequests::TokenBudget`,
  `ScanPaidPrsActivity#pr_auto_continue_token_limit_budget`,
  `CheckQualityGateActivity#pr_auto_continue_token_limit_result`.
  *Test:* `spec/temporal/activities/mark_escalated_activity_spec.rb`,
  `spec/services/pull_requests/token_budget_spec.rb`.

## Clearing an escalation

- [x] **PR-ESCALATION-005** — When an escalation is cleared by an owner-initiated
  path (the owner removing `paid-escalated`, a verified owner conversion to
  draft while escalated, or an operator Unblock action), the system SHALL apply
  one clearing operation that clears the escalated phase and the escalation
  reason, removes `paid-escalated` from the pull request's labels, zeroes
  `draft_review_count`, `pr_followup_count`, `review_goal_retry_count`, and
  `stuck_confirmation_count`, stamps `review_goal_retry_reset_at` and
  `operational_failure_reset_at`, and clears `ci_retry_requested_at`.
  *Code:* `Issue#clear_escalation!`, `DismissEscalationActivity#execute`,
  `ScanPaidPrsActivity#maybe_restart_draft`.
  *Test:* `spec/models/issue_spec.rb`,
  `spec/temporal/activities/dismiss_escalation_activity_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **PR-ESCALATION-033** — A ready or escalated pull request SHALL restart
  from a draft conversion only when provider-neutral timeline history records a
  `converted_to_draft` event by a trusted owner after the current cycle began
  and the live draft PR HEAD equals the HEAD recorded for that cycle. An
  escalated pull request's cycle begins at its escalation. A ready cycle SHALL
  retain the timestamp and HEAD first observed ready, independently of ordinary
  scan timestamps. A HEAD first observed while already draft SHALL NOT acquire
  a ready-cycle grant. Concurrent scans SHALL consume that transition once only.
  Label integration mode SHALL NOT itself deny a ready-phase owner conversion.
  In ignored mode, escalated PRs SHALL retain the local `PullRequests::Unblock`
  contract instead of accepting provider conversion as escalation dismissal.
  Provider history and label calls SHALL occur outside the issue row lock; the
  atomic state transition SHALL reject changed cycle identity. Ready activities SHALL reject an already
  escalated source phase before changing the provider PR; scanners SHALL stop
  ready-phase dispatch when its conditional state transition is refused. Draft
  recovery SHALL reject missing cycle evidence or changed HEAD before fetching
  provider history.
  The system SHALL fail closed and preserve the escalation, counters, reset
  markers, token allowance, and holds when the PR was already draft, history is
  unavailable, the actor is untrusted, the event is old, or the HEAD changed.
  *Code:* `MarkEscalatedActivity#execute`, `Issue#mark_pr_ready!`,
  `MarkPrReadyActivity#execute`, `ScanPaidPrsActivity#maybe_restart_draft`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_restart_label_spec.rb`.

- [x] **PR-ESCALATION-006** — When an escalation is cleared with a live draft
  observation, the system SHALL set the pull request's review phase to
  `restarted` if the pull request is a draft and to `ready` otherwise. The
  owner-initiated unblock carries no such observation and always clears to
  `restarted` (PR-ESCALATION-014).
  *Code:* `Issue#clear_escalation!`.
  *Test:* `spec/models/issue_spec.rb`.

- [x] **PR-ESCALATION-007** — When a `pr_auto_continue_token_limit` escalation
  is cleared, the system SHALL snapshot the recorded automatic-run usage and
  grant that pull request one additional allowance equal to the project's
  token cap at the time of the owner action. The scanner and quality gate SHALL
  expose the total usage, effective limit, and remaining allowance, and SHALL
  escalate and block automatic runs again when that allowance is exhausted.
  A later project-cap change SHALL not alter an already granted allowance. A
  pre-existing timestamp-only override SHALL grant no allowance and SHALL be
  evaluated against the current project cap without resetting recorded usage.
  *Code:* `Issue#clear_escalation!`,
  `ScanPaidPrsActivity#pr_auto_continue_token_limit_breach`,
  `CheckQualityGateActivity#pr_auto_continue_token_limit_result`.
  *Test:* `spec/models/issue_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/temporal/activities/check_quality_gate_activity_spec.rb`.

- [x] **PR-ESCALATION-008** — When an `operational_failures` escalation is
  dismissed automatically because its failure signals recovered, the system
  SHALL release the escalation without zeroing `draft_review_count`,
  `pr_followup_count`, `review_goal_retry_count`, or
  `stuck_confirmation_count`.
  *Code:* `ScanPaidPrsActivity#escalation_dismissed?`,
  `DismissEscalationActivity#execute`.
  *Test:* `spec/temporal/activities/dismiss_escalation_activity_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **PR-ESCALATION-032** — When a fresh pull-request scanner pass has
  established the exact current head and exact-current-head review provenance
  shows a `failure_streak` is recovered, the system SHALL dismiss only that obsolete
  system escalation. It SHALL preserve all follow-up and review counters,
  reset markers, token allowance/spend, attempts, and unrelated technical
  blockers; it SHALL record the system-initiated dismissal with the exact head
  SHA and establishing review run ID and completion time; and it SHALL not
  queue replacement work, approve, or merge. Completed
  `create_pr` runs, old-head review evidence, unresolved current failure
  signals, owner holds, other escalation reasons, and failed live retrieval SHALL NOT manufacture
  recovery. System dismissal SHALL require a successful live review-feedback
  evaluation; owner-initiated dismissal SHALL retain its existing follow-up path. A delayed escalation transition SHALL revalidate the governing
  streak so it cannot overwrite a recovered state.
  *Code:* `PullRequests::ProgressState`,
  `ScanPaidPrsActivity#escalation_dismissal_details`,
  `MarkEscalatedActivity#escalation_still_applies?`,
  `GitHubPollWorkflow#handle_dismiss_escalation`.
  *Test:* `spec/services/pull_requests/progress_state_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/temporal/activities/dismiss_escalation_activity_spec.rb`,
  `spec/temporal/activities/mark_escalated_activity_spec.rb`,
  `spec/temporal/workflows/git_hub_poll_workflow_spec.rb`.

- [x] **PR-ESCALATION-009** — When a trusted GitHub user removes the
  `paid-escalated` label from an escalated pull request, the next scan of that
  pull request SHALL detect that removal from the pull request's label event
  history and clear the escalation as owner-initiated.
  *Code:* `ScanPaidPrsActivity#escalation_dismissed?`,
  `Automation::LabelPolicy.trusted_user_removed_label?`,
  `ScanPaidPrsActivity#dismiss_escalation_trigger`,
  `Automation::Strategies::AutoReview#evaluate`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **PR-ESCALATION-019** — If the `paid-escalated` label is absent from an
  escalated pull request without a recorded removal by a trusted GitHub user
  within the current escalation cycle (for example the label write failed when
  the pull request was escalated, the label event history cannot be fetched,
  or the only trusted removal predates the current cycle marker), then the
  system SHALL NOT treat the absence as an owner dismissal and SHALL leave the
  escalation in place.
  *Code:* `ScanPaidPrsActivity#escalation_dismissed?`,
  `Automation::LabelPolicy.trusted_user_removed_label?`,
  `MarkEscalatedActivity#execute`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **PR-ESCALATION-021** — While a pull request's review phase is
  `escalated` and the `paid-escalated` label is absent without a removal by a
  trusted GitHub user, the scan SHALL re-apply the label to the pull request on
  GitHub, so the label always reflects the hold rather than drifting from it.
  *Code:* `ScanPaidPrsActivity#reapply_escalation_label_if_missing`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **PR-ESCALATION-020** — While a pull request is escalated, the scan
  staleness ceiling SHALL apply regardless of the pull request's author, so
  that a pull request whose GitHub `updated_at` has stopped advancing is still
  rescanned and its recovery can be detected.
  *Code:* `ScanPaidPrsActivity#scan_age_exceeds_ceiling?`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

## Unblock action

- [x] **PR-ESCALATION-014** — When an authorized user unblocks a listed pull
  request, the system SHALL apply the escalation clearing operation under a row
  lock on the pull request and remove `paid-escalated` from the pull request on
  GitHub, and SHALL NOT enqueue an agent run. The unblock SHALL return the pull
  request to the `restarted` phase, so the next scan advances it to `ready` only
  when the provider reports it non-draft. The unblock SHALL NOT release the
  operator's per-PR auto-continue pause on a pull request that also holds it.
  *Code:* `PullRequests::Unblock`,
  `Projects::AgentRunsController#unblock_escalation`.
  *Test:* `spec/services/pull_requests/unblock_spec.rb`,
  `spec/requests/agent_runs_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **PR-ESCALATION-015** — If an unblock is requested for a pull request
  that is no longer open, then the system SHALL refuse the unblock, leave the
  pull request's counters unchanged, and refresh the listing.
  *Code:* `PullRequests::Unblock`,
  `Projects::AgentRunsController#unblock_escalation`.
  *Test:* `spec/services/pull_requests/unblock_spec.rb`,
  `spec/requests/agent_runs_spec.rb`.

- [x] **PR-ESCALATION-016** — If removing `paid-escalated` from GitHub fails
  during an unblock, then the system SHALL still apply the local escalation
  clearing and SHALL log the failure rather than aborting the unblock.
  *Code:* `PullRequests::Unblock`.
  *Test:* `spec/services/pull_requests/unblock_spec.rb`.

- [x] **PR-ESCALATION-017** — Unblocking a pull request SHALL be authorized by
  the same policy as running an agent on its project.
  *Code:* `Projects::AgentRunsController#unblock_escalation`, `ProjectPolicy`.
  *Test:* `spec/requests/agent_runs_spec.rb`,
  `spec/policies/project_policy_spec.rb`.

- [x] **PR-ESCALATION-022** — When the system prompts the operator to confirm
  an unblock, and when it reports that unblock's outcome, whether applied or
  refused, it SHALL identify the pull request by its project's `owner/repo`
  alongside its number, because the Inbox spans every authorized project in
  the account and a number alone does not identify a pull request there.
  *Code:* `app/views/dashboard/_inbox_detail_escalated_pr.html.erb`,
  `Projects::AgentRunsController#unblock_flash`.
  *Test:* `spec/requests/inbox_spec.rb`, `spec/requests/agent_runs_spec.rb`.

- [x] **PR-ESCALATION-023** — When an unblock succeeds on a pull request the
  operator has also paused, the outcome SHALL tell the operator where that
  remaining pause can be released, because clearing the escalation removes the
  pull request from the Inbox while the pause still holds it, and the release
  control is not on that surface.
  *Code:* `Projects::AgentRunsController#unblock_flash`.
  *Test:* `spec/requests/agent_runs_spec.rb`.

## Escalating an unanswered approval gate

The four agent-failure reasons above denote Paid failing. An
`awaiting_approval` escalation denotes the opposite: the PR is green, every
automatic-merge precondition except owner approval is satisfied, and nobody
has answered the approval gate. Past a ceiling, "nobody is coming" is a
genuine failure, and escalation is the backstop — the inbox entry and the
review re-request get the first chance to work; this fires only when they
have failed for long enough.

- [x] **PR-ESCALATION-024** — While a ready-phase pull request satisfies
  every automatic-merge precondition except owner approval, and that state
  has persisted longer than the project's configured approval-wait ceiling,
  the scan SHALL escalate the pull request with the `awaiting_approval`
  escalation reason, and SHALL escalate it exactly once per wait. Escalation
  SHALL NOT fire before the ceiling, so the inbox entry and the
  review-re-request paths keep priority.
  *Code:* `ScanPaidPrsActivity#scan_ready_pr`,
  `ScanPaidPrsActivity#track_approval_wait!`,
  `ScanPaidPrsActivity#approval_wait_exceeds_ceiling?`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **PR-ESCALATION-025** — The approval wait SHALL be measured from the
  scan's first observation that the pull request is blocked only on
  approval, not from pull request creation, and the measured wait SHALL
  reset whenever any non-approval blocking signal appears, so that a pull
  request blocked by any non-approval signal does not escalate under the
  `awaiting_approval` reason.
  *Code:* `ScanPaidPrsActivity#track_approval_wait!`,
  `ScanPaidPrsActivity#blocked_only_on_approval?`,
  `MarkEscalatedActivity#execute`, `Issue#clear_escalation!`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **PR-ESCALATION-026** — An `awaiting_approval` escalation SHALL be
  recorded with its own `pr_escalation_reason` member that inherits none of
  the behavior attached to the agent-failure reasons (including the
  `pr_auto_continue_token_limit` override stamped by
  `Issue#clear_escalation!`), and its escalation comment SHALL name
  re-approval as the remedy instead of the agent-failure resolution steps.
  *Code:* `Issue::PR_ESCALATION_REASON_AWAITING_APPROVAL`,
  `MarkEscalatedActivity#escalation_resolution_steps`,
  `Issue#clear_escalation!`.
  *Test:* `spec/temporal/activities/mark_escalated_activity_spec.rb`,
  `spec/models/issue_spec.rb`.

- [x] **PR-ESCALATION-027** — When the owner approves a pull request
  escalated for `awaiting_approval`, the next scan SHALL route it to
  auto-merge without requiring label removal or any other manual step, and
  the scan SHALL NOT re-escalate it while the escalation cycle is current.
  *Code:* `ScanPaidPrsActivity#scan_escalated_pr`,
  `ScanPaidPrsActivity#escalation_dismissed?`,
  `MarkEscalatedActivity#escalation_still_applies?`,
  `MergePullRequestActivity#execute`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/temporal/activities/mark_escalated_activity_spec.rb`.

## Migration

- [x] **PR-ESCALATION-018** — The migration retiring the escalation-set pause
  SHALL release the operator's per-PR auto-continue pause on every open pull
  request whose review phase is `escalated`, and SHALL leave that pause
  unchanged on every other pull request.
  *Code:* `db/migrate/20260819042625_release_escalation_set_auto_continue_pause.rb`.
  *Test:* `spec/migrations/release_escalation_set_auto_continue_pause_spec.rb`.

## Temporary suspension

- [x] **PR-ESCALATION-028** — While a project's suspension deadline is in the
  future, the system SHALL admit automatic PR work without applying ready-phase
  follow-up count/failure-streak or cumulative PR token limits at scanner and
  execution boundaries. Other escalation and merge gates SHALL remain active.
  *Code:* `Project`, `Activities::ScanPaidPrsActivity`,
  `Activities::CheckQualityGateActivity`, `Activities::MarkEscalatedActivity`.
  *Test:* `spec/models/project_escalation_suspension_spec.rb`,
  `spec/temporal/activities/check_quality_gate_activity_spec.rb`,
  `spec/temporal/activities/mark_escalated_activity_spec.rb`.
- [x] **PR-ESCALATION-029** — When the deadline is absent, cleared or reached,
  the system SHALL enforce the configured limits using retained history and
  allowances, without requiring a scheduled restoration action. A suspension
  SHALL apply only to its project and SHALL NOT clear existing escalations.
  *Code:* `Project`, `Activities::ScanPaidPrsActivity`.
  *Test:* `spec/models/project_escalation_suspension_spec.rb`.
- [x] **PR-ESCALATION-030** — The system SHALL expose the deadline through
  authorized project settings and the project settings tool and SHALL audit
  the accepted UTC deadline or explicit clearing using their existing actor-bound
  settings audit.
  *Code:* `ProjectsController#update`, `Tools::UpdateProjectSettings#perform`,
  `app/views/projects/edit.html.erb`.
  *Test:* `spec/requests/projects_spec.rb`,
  `spec/mcp/tools/update_project_settings_spec.rb`.

- [x] **PR-ESCALATION-031** — When a submitted suspension deadline has an
  invalid type, calendar date or missing time zone, the system SHALL reject
  it before saving and SHALL preserve the input in the settings error form,
  leaving the previously stored deadline unchanged.
  *Code:* `Project`, `ProjectsController#update`, `Tools::UpdateProjectSettings#perform`,
  `app/views/projects/edit.html.erb`.
  *Test:* `spec/models/project_escalation_suspension_spec.rb`,
  `spec/requests/projects_spec.rb`,
  `spec/mcp/tools/update_project_settings_spec.rb`.
