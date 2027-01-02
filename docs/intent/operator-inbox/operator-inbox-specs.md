# EARS Specs: Operator Inbox

> Testable claims for the unified operator inbox.
> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r OPERATOR-INBOX-001`).

- [x] **INBOX-PROGRESS-001** — When an operator selects an issue-backed Inbox
  item, the system SHALL expose an ordered progress projection whose
  milestones have a label, one of `complete`, `current`, `waiting`, `blocked`,
  `stale`, `not_applicable`, or `unknown`, source evidence, and a next action
  when known. The projection SHALL keep design approval, test review, code
  review, owner approval, and merge as independent gates.
  *Code:* `app/services/inbox/progress_projection.rb`.
  *Test:* `spec/services/inbox/progress_projection_spec.rb`.

- [x] **INBOX-PROGRESS-002** — For a human-led feature, design approval SHALL
  be current only when every feature intent linked to the work item's source
  issue has an immutable approval revision matching every linked design PR
  head; changed heads SHALL be `stale`. Strict-TDD test verdicts and
  PR merge assessment evidence SHALL be bound to the current PR head, and
  missing current evidence SHALL be `unknown`, never `complete`.
  *Code:* `app/services/inbox/progress_projection.rb`,
  `app/temporal/activities/scan_paid_prs_activity.rb`.
  *Test:* `spec/services/inbox/progress_projection_spec.rb`.

- [x] **INBOX-PROGRESS-003** — The selected web detail, API detail, and Inbox
  contextual chat SHALL use the same progress projection. Inbox lists and
  badge counts SHALL not construct it or fetch remote state per item.
  *Code:* `app/views/dashboard/_inbox_detail.html.erb`,
  `app/serializers/api/v1/inbox_entry_serializer.rb`,
  `app/services/inbox/chat_context.rb`.
  *Test:* `spec/services/inbox/progress_projection_spec.rb`,
  `spec/requests/api/v1/inbox_spec.rb`, `spec/services/inbox/chat_context_spec.rb`.

- [x] **INBOX-PROGRESS-004** — The selected detail SHALL present responsive,
  keyboard-operable milestone disclosures with textual states and prominent
  next actions for each independent outstanding gate. Evidence and revisions
  SHALL be collapsed initially; the sole current milestone SHALL have
  `aria-current`, and multiple current gates SHALL remain separate. The shared
  projection SHALL name the responsible role without granting execution
  authority.
  *Code:* `app/services/inbox/progress_projection.rb`,
  `app/services/inbox/workflow_milestones.rb`,
  `app/views/dashboard/_inbox_workflow_milestones.html.erb`.
  *Test:* `spec/services/inbox/workflow_milestones_spec.rb`,
  `spec/views/dashboard/inbox_workflow_milestones_partial_spec.rb`,
  `spec/system/inbox_workflow_milestones_spec.rb`.

- [x] **OPERATOR-INBOX-001** — When a signed-in user opens the inbox, the
  system SHALL list actionable clarifying-question entries drawn from the
  existing needs-input queue, preserving the user's project visibility and any
  explicit project scope filter.
  *Code:* `app/services/inbox/queue.rb`, `app/controllers/inbox_controller.rb`.
  *Test:* `spec/services/inbox/queue_spec.rb`, `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-022** — When an operator opens a selected issue, pull
  request, or feature Inbox detail, the system SHALL load a bounded,
  reverse-chronological action timeline keyed by stable subject identity rather
  than Inbox entry identity. Each event SHALL expose its action, actor/source,
  attempted or completed/failed result, time, relevant revision, and safe
  evidence link; a prior failed run SHALL remain visible without replacing a
  later completed result or current progress. Scanner-observed owner approval,
  pending manual merge, approval invalidation by a newer revision, and later
  reapproval SHALL be separate, replay-safe events derived from explicit
  scanner approval evidence rather than blocker exhaustion. Selected web
  details SHALL offer a cursor-backed continuation when older events exist,
  and API detail clients SHALL be able to advance the bounded timeline with a
  dedicated history cursor and limit. Inbox list and count queries SHALL NOT
  load per-row history or make live GitHub calls. The action-history header
  SHALL summarize the known number of processing attempts and Inbox
  appearances, identify repeated returns without requiring timeline reading,
  and label those counts as known when the persisted coverage boundary leaves
  older activity unavailable. Processing attempts SHALL come from the same
  durable agent-run projection as the timeline; retry-cap appearances SHALL
  use the issue's durable distinct-abandonment count, and other recorded Inbox
  returns SHALL use item-occurrence-keyed ledger events while excluding
  retry-lane events already represented by that counter. Token-budget-exceeded
  runs SHALL therefore count as processing attempts without a synthetic
  return event or inferred older history.
  *Code:* `app/services/inbox/action_history.rb`,
  `app/services/inbox/action_history_page.rb`,
  `app/services/inbox/chat_context.rb`,
  `app/services/inbox/merge_assessment_history_recorder.rb`,
  `app/serializers/api/v1/inbox_entry_serializer.rb`,
  `app/views/dashboard/_inbox_detail.html.erb`.
  *Test:* `spec/services/inbox/action_history_spec.rb`,
  `spec/services/inbox/chat_context_spec.rb`, `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-023** — When Paid records an Inbox removal or restore,
  it SHALL append a deduplicated, subject-keyed Paid event without changing the
  underlying work. When a subject's persisted coverage boundary starts after
  its GitHub lifetime, the detail and API SHALL continue to identify the prior
  interval as incomplete after newer events arrive rather than treating any
  event as proof of complete coverage or fabricating GitHub history from
  current state.
  *Code:* `app/services/inbox/history_recorder.rb`,
  `app/services/inbox/removals.rb`.
  *Test:* `spec/models/inbox_history_event_spec.rb`,
  `spec/services/inbox/action_history_spec.rb`,
  `spec/services/inbox/removals_spec.rb`.

- [x] **OPERATOR-INBOX-002** — When a planning workflow records an open
  `plan_pending_review` decomposition decision and the user can manage the
  project, the system SHALL expose that pending review as a `plan_review`
  inbox entry until a later workflow decision closes it.
  *Code:* `app/services/inbox/queue.rb`, `app/models/decomposition_decision.rb`.
  *Test:* `spec/services/inbox/queue_spec.rb`.

- [x] **OPERATOR-INBOX-002A** — When an open PR's persisted auto-merge blocker
  snapshot reduces to approval-only failures (`owner_approved` and/or
  `reviews_fresh`) with no other failed or not-evaluated blockers, the system
  SHALL expose that PR as a `merge_approval` inbox entry until a later PR scan
  records a non-approval blocker, a fresh approval, or a merge/close outcome.
  *Code:* `app/services/inbox/queue.rb`, `app/services/inbox/merge_approval.rb`.
  *Test:* `spec/services/inbox/queue_spec.rb`, `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-002K** — When an open ready PR belongs to an authorized
  project with auto-merge off, the system SHALL surface the same
  `merge_approval` lane without relying on permission to execute an automatic
  merge: approval-only current-head failures SHALL say whether review or
  re-approval is needed, and a fully clear assessment SHALL say that a manual
  merge decision is needed. CI, dependency, conflict, review-feedback, and
  unevaluated policy signals SHALL keep the PR out of the actionable lane
  rather than implying merge readiness. The queue, badge, filter availability,
  API serializer, and supported GitHub action SHALL share that predicate;
  test-review, escalation, and structured hold lanes retain their existing
  precedence and no automatic merge is enabled by visibility alone. A trusted
  per-PR auto-merge activation excludes the PR from this manual-action lane even
  when the project mode is `off`, because it authorizes the scanner's automatic
  merge path; a structured hold remains visible and blocks that path.
  Guidance SHALL be derived from the structured hold, approval freshness,
  remaining blockers, and effective per-PR auto-merge activation state — never
  from a rendered summary. When a recorded approval is stale, the Inbox SHALL
  say that commits were added after it even if GitHub still displays Approved,
  and show approved/current revisions, assessment time, and a comparison link
  when the scan captured that evidence. Each blocking approval (owner and any
  configured manual reviewer, evaluated independently — see AUTO-MERGE-006)
  that failed freshness SHALL be surfaced with its approver login and
  per-approver comparison link, so a fresh owner re-approval does not mask a
  stale configured manual reviewer approval (#4519). With automatic merge
  inactive, guidance SHALL direct the operator to review the current changes
  and make the manual merge decision on GitHub; re-approval alone SHALL NOT
  be described as triggering a Paid merge or clearing the Inbox item. A draft
  execution failure SHALL route through its technical-recovery owner, never
  this lane, and a prior failed execution SHALL NOT replace manual-merge
  guidance after a PR reaches `ready` with a current policy assessment. With automatic merge active, it
  SHALL say that current-revision approval causes a later scan to reevaluate
  subject to remaining checks and policy, not promise a merge. The web
  detail, API, chat context, and displayed blocker next actions SHALL use
  the same guidance.
  Queue, badge and filter availability SHALL batch recovery policy and state
  reads independently of candidate count, while final merge authorization
  continues to use fresh uncached persisted evidence.
  *Code:* `app/services/inbox/merge_approval.rb`, `app/services/inbox/queue.rb`,
  `app/services/inbox/count.rb`, `app/services/inbox/availability.rb`,
  `app/views/dashboard/_inbox_detail_merge_approval.html.erb`,
  `app/temporal/activities/scan_paid_prs_activity.rb`.
  *Test:* `spec/services/inbox/queue_spec.rb`, `spec/services/inbox/count_spec.rb`,
  `spec/services/inbox/availability_spec.rb`, `spec/requests/inbox_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **OPERATOR-INBOX-002M** — When a terminal `create_pr` run leaves its
  source issue with a matching open draft pull request, failure finalization
  SHALL park the source issue in `manual_review` instead of the retryable
  `failed` state. The existing manual-review Inbox entry SHALL identify the
  draft pull request and current recorded head, show the sanitized run stop
  reason and the release condition for review readiness, and link to the
  failed run as the bounded recovery action. When a replacement recovery run
  is queued or running, the entry SHALL retain the terminal stop evidence and
  expose that active run instead of becoming an unknown hold. The draft pull
  request SHALL NOT
  also appear as a `merge_approval` decision. A structured
  `paid-hold-review` on that pull request remains an independent human-only
  decision and SHALL remain visible. When GitHub later reports that pull
  request ready or closed, reconciliation SHALL clear only matching source
  recovery holds while retaining their failed-run history. A missing parent link
  SHALL NOT strand the hold when a matching failed/retried `create_pr` run
  identifies its source issue in the same project. Unrelated manual-review
  reasons and independent pull-request holds SHALL remain unchanged. Failure
  finalization SHALL reload the source under its row lock before deciding its
  state. Cleanup SHALL serialize the current PR endpoint before locking source
  rows and SHALL reject a PR that has returned to draft/restarted. A cleanup
  reason SHALL exactly match the canonical sanitized, bounded reason from a
  same-project terminal/retried producer; a shared prefix is insufficient.
  *Code:* `app/temporal/activities/mark_agent_run_failed_activity.rb`,
  `app/services/inbox/manual_review_recovery.rb`,
  `app/services/inbox/reconcile_manual_review_recovery.rb`,
  `app/services/inbox/queue.rb`.
  *Test:* `spec/services/inbox/reconcile_manual_review_recovery_spec.rb`,
  `spec/services/inbox/reconcile_manual_review_recovery_concurrency_spec.rb`,
  `spec/temporal/activities/mark_agent_run_failed_activity_concurrency_spec.rb`,
  `spec/temporal/activities/mark_agent_run_failed_activity_spec.rb`,
  `spec/services/inbox/queue_spec.rb`, `spec/services/inbox/count_spec.rb`,
  `spec/requests/api/v1/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-024** — When an operator selects a supported pull-request
  Inbox entry (`merge_approval`, `escalated_pr`, or `test_review_pending`), the
  system SHALL expose one typed workflow-milestone projection to the detail
  pane, API, and contextual chat. Issue-backed lanes that do not represent this
  pull-request workflow SHALL omit the projection. Each milestone SHALL provide
  a short textual state (`completed`, `current`, `waiting`, `blocked`, `stale`,
  `not_applicable`, or `unknown`) and expandable reason, evidence revision,
  actor when known, exact action, and relevant GitHub link. The current action
  SHALL be announced in the detail pane and use `aria-current`; manual-merge
  projects SHALL state that approval and merge are separate actions. Strict TDD
  SHALL show test review before implementation, and linked approval-gated
  feature designs SHALL appear only when applicable. The projection SHALL use
  persisted local evidence and SHALL NOT add remote calls to Inbox list/count
  rendering. A pending test-review lane SHALL show test review as the current
  action regardless of whether the project uses strict or non-strict TDD;
  outside that lane, non-strict projects SHALL show tests as not applicable.
  *Code:* `app/services/inbox/workflow_milestones.rb`,
  `app/views/dashboard/_inbox_workflow_milestones.html.erb`,
  `app/serializers/api/v1/inbox_entry_serializer.rb`,
  `app/services/inbox/chat_context.rb`.
  *Test:* `spec/services/inbox/workflow_milestones_spec.rb`,
  `spec/serializers/api/v1/inbox_entry_serializer_spec.rb`.

- [x] **OPERATOR-INBOX-002B** — When a visible notification is active and
  `blocking: true`, the system SHALL expose it as an `action_required` inbox
  entry until the notification resolves or is dismissed, reusing notification
  metadata for remediation copy and its persisted description for inline
  context instead of introducing a separate persistence model. When
  `recommended_action` is absent, the entry SHALL use the notification
  description as its summary. The publish boundary SHALL reject a blocking
  notification that has neither a non-blank description nor remediation
  guidance. Informational status/history notifications, including automatic
  code-scanning verification waits, SHALL remain outside this lane and its
  badge; credential and configuration notifications that require an operator
  correction remain blocking entries. The detail pane's full-page
  destinations — the linked action URL (`notification.action_url`) and the
  "View Agent Run" link for `AgentRun` subjects — SHALL opt out of the
  `inbox-detail` Turbo frame (`data-turbo-frame="_top"`) so they navigate the
  full page instead of leaving a "Content missing" placeholder in the pane
  (#4501); external GitHub links keep their `target="_blank"` behavior.
  *Code:* `app/services/inbox/queue.rb`, `app/services/inbox/count.rb`,
  `app/views/dashboard/_inbox_detail_action_required.html.erb`.
  *Test:* `spec/services/inbox/queue_spec.rb`, `spec/requests/inbox_spec.rb`,
  `spec/services/inbox/count_spec.rb`.

- [x] **OPERATOR-INBOX-002C** — When an open pull request's review phase is
  `escalated` and its project is within the operator's authorized Inbox
  visibility (`INBOX-FOUNDATION-006` — account isolation plus owner
  visibility, independent of automatic work-selection eligibility; the same
  scope every other inbox kind uses), the system SHALL
  expose that pull request as an `escalated_pr` inbox entry showing the
  escalation reason, how long it has been stopped (`pr_escalation_started_at`,
  falling back to `updated_at`), and the tripped counters computed by
  `Inbox::EscalatedPullRequests` (reused, not reimplemented), including its
  operator-paused indicator when the pull request is both escalated and
  paused. The entry SHALL offer the `unblock_escalation` clearing action for
  every reason except `awaiting_approval`, for which the entry SHALL instead
  direct the operator to re-approve the pull request on GitHub. The entry
  SHALL clear on every recovery path the escalation itself clears through
  (label removal, draft conversion, Unblock from either the dashboard or the
  inbox, and operational auto-dismissal), and an escalation with reason
  `awaiting_approval` SHALL remain a visible inbox entry across the `ready` →
  `escalated` transition rather than disappearing from the queue and the nav
  badge. The queue SHALL pass its authorized project IDs to the existing
  escalated-PR projection so its query excludes unrelated authorized projects
  before project and account preloads. A selected-entry request — the detail
  frame or a full-page show — SHALL pass its parsed record ID to that same
  projection; a missing or resolved direct link therefore performs a bounded
  authorized lookup before its existing filtered-Inbox redirect.
  *Code:* `app/services/inbox/escalated_pull_requests.rb`,
  `app/services/inbox/queue.rb`, `app/services/inbox/count.rb`,
  `app/controllers/inbox_controller.rb`, `app/controllers/projects/agent_runs_controller.rb`,
  `app/views/dashboard/_inbox_detail_escalated_pr.html.erb`.
  *Test:* `spec/performance/inbox/escalated_pull_requests_spec.rb`,
  `spec/services/inbox/queue_spec.rb`, `spec/services/inbox/count_spec.rb`,
  `spec/requests/inbox_spec.rb`, `spec/requests/agent_runs_spec.rb`.

- [x] **OPERATOR-INBOX-002D** — When an open issue's `paid_state` is
  `manual_review` and its project is within the operator's authorized Inbox
  visibility (`INBOX-FOUNDATION-006` — account isolation plus owner
  visibility, independent of automatic work-selection eligibility; the same
  scope every other inbox kind uses), the system SHALL expose that issue as
  a `manual_review` inbox entry showing why
  automation stopped (`manual_review_reason`) and how long it has been stopped
  (`manual_review_started_at`, falling back to `updated_at` for legacy rows —
  `ISSUE-ENHANCEMENT-012`). The entry SHALL offer an operator-triggered manual
  `enhance_issue` run as its clearing action, since automatic picking excludes
  `manual_review` and only an explicit operator-triggered run resumes work
  (`ISSUE-ENHANCEMENT-011`). Queuing that run SHALL transition the issue out
  of `manual_review` in the same request — inside the same transaction that
  creates the run — so the entry clears from the queue and the badge at queue
  time rather than when the workflow eventually starts the run (#3853); a
  failed queue attempt (budget, no runnable runner) SHALL leave the issue in
  `manual_review` and the entry in the inbox, and a repeated/stale click
  SHALL yield a "no longer waiting for manual review" message instead of an
  active-run error. The entry SHALL clear when the issue leaves
  `manual_review` or its underlying GitHub issue closes.
  `Dashboard::EligibilityBreakdown` SHALL report `manual_review` as its own
  named bucket instead of folding it into the unnamed `other_excluded`
  remainder, and `Inbox::Count`'s cached badge SHALL invalidate on transitions
  into and out of `manual_review` via `Dashboard::CacheVersion`'s `INBOX_SCOPE`.
  The Inbox nav filter (`app/views/inbox/index.html.erb`) SHALL offer a
  `manual_review` tab alongside the other kinds, and the empty-state copy
  SHALL name every lane kind the queue exposes, not a stale subset (#3908).
  The detail pane SHALL link to the entry's underlying GitHub issue, and, when
  `IssueEnhancements::StopForManualReview`'s marker comment can be resolved
  (`Inbox::ManualReviewCommentLink`), to that enhancement comment directly, so
  an operator can read the analysis the state was derived from without
  digging through the issue thread (#3908).
  When the issue's `needs_input_questions` is present (preserved by
  `EnhanceIssueActivity` from the terminal round's parseable clarifying
  questions, and kept by `IssueEnhancements::StopForManualReview` on every
  stop path — `ISSUE-ENHANCEMENT-011`), the entry SHALL also carry those
  questions and the detail pane SHALL render the same clarifying-questions
  answer form `clarifying_questions` entries use, submitting to the same
  `ClarifyingQuestionsController#create` endpoint. Submitting SHALL clear
  `manual_review` (via `ClarifyingQuestions::ClearNeedsInput`, which accepts
  `manual_review` as a clearable source state), reset
  `enhance_issue_rounds`, and post the standard answer-marker comment — the
  entry then clears the same way any other answered-and-cleared entry does.
  When a `create_feature` run is paused on the issue (RDR-053), clearing
  SHALL resume that run under the same `in_progress` queue-time flip an
  operator-triggered run gets, rather than leaving the issue in a lane
  auto-pick skips until the run completes. An entry with no preserved
  questions renders the state + "Start
  enhancement run" button only, as before.
  *Code:* `app/services/inbox/queue.rb`, `app/services/inbox/count.rb`,
  `app/services/inbox/manual_review_comment_link.rb`,
  `app/services/dashboard/eligibility_breakdown.rb`, `app/models/issue.rb`,
  `app/controllers/projects/agent_runs_controller.rb`,
  `app/controllers/projects/clarifying_questions_controller.rb`,
  `app/services/clarifying_questions/clear_needs_input.rb`,
  `app/views/inbox/index.html.erb`,
  `app/views/dashboard/_inbox_detail_manual_review.html.erb`,
  `app/views/dashboard/_inbox_clarifying_answer_form.html.erb`.
  *Test:* `spec/services/inbox/queue_spec.rb`, `spec/services/inbox/count_spec.rb`,
  `spec/services/dashboard/eligibility_breakdown_spec.rb`,
  `spec/requests/inbox_spec.rb`, `spec/requests/agent_runs_spec.rb`,
  `spec/requests/projects/clarifying_questions_spec.rb`.

- [x] **OPERATOR-INBOX-002L** — When an open issue is in `manual_review`, the
  Inbox SHALL classify its recovery from durable producer provenance rather
  than from the rendered reason: the dedicated reopen-review gate, unresolved
  dependency records, scanner remediation-attempt status, and enhancement
  provenance each select their existing recovery path. Clarifying-question
  answers and enhancement retries SHALL be available only when enhancement
  provenance selects that recovery path; retained questions SHALL NOT clear a
  newer non-enhancement hold. Unknown provenance
  SHALL remain visible and offer no speculative retry. Reopen review SHALL
  show the current GitHub revision and require an authorized, non-blank
  revision-bound validation reason before recording the decision and returning
  the issue to normal admission; it SHALL not create an enhancement run.
  Dependency holds SHALL link to their owner/reference and remain held until
  that dependency resolves. Scanner recurrence SHALL retain scanner evidence
  and its verification recovery: a `verification_failed` attempt (the scanner
  reconfirmed the finding in a matching post-merge analysis) SHALL expose an
  "Authorize new remediation" action that queues one new create_pr run and
  returns the issue to normal admission; a `verification_blocked` attempt
  (pending or insufficient evidence) SHALL NOT offer that action, since
  `SecurityAlerts::VerifyMergedRemediationAttempts` already revisits it on the
  next scan and a competing manually-triggered fix PR would race that
  verifier. Only enhancement holds retain the existing question form and
  enhancement retry. Before any enhancement retry, scanner remediation
  authorization, or reopen decision clears a hold, the service SHALL refuse
  when queued or running work for the issue still needs reconciliation.
  *Code:* `app/services/inbox/manual_review_recovery.rb`,
  `app/services/issues/resolve_reopen_review.rb`,
  `app/controllers/projects/agent_runs_controller.rb`,
  `app/views/dashboard/_inbox_detail_manual_review.html.erb`.
  *Test:* `spec/services/inbox/manual_review_recovery_spec.rb`,
  `spec/services/issues/resolve_reopen_review_spec.rb`,
  `spec/requests/agent_runs_spec.rb`, `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-002E** — When an open issue or pull request has
  `runner_retry_abandoned_at` set (parked by
  `Issue#abandon_due_to_runner_retry_cap!` after every available runner hit
  the per-issue retry cap or after one automated goal exhausted its run-level
  retry budget, or by
  `Issue#abandon_due_to_push_permission_rejection!` when the GitHub App
  installation token lacks a required permission) and its project is within
  the operator's authorized Inbox visibility (`INBOX-FOUNDATION-006` —
  account isolation plus owner visibility, independent of automatic
  work-selection eligibility; the same scope every other inbox kind uses), the
  system SHALL expose retry-abandoned records only through the Inbox, not a
  duplicate Dashboard panel, showing why
  automation stopped (`runner_retry_abandon_reason`) and how long it has
  been stopped (`runner_retry_abandoned_at`). The entry SHALL distinguish
  `push_permission_abandoned?` (the GitHub App lacked a required permission —
  prefixed `Push rejected:`) from the runner-retry-cap case in both the list
  and detail views via the Push Blocked vs Retry Cap badge split, so operators
  can pick the right remediation (re-grant
  the GitHub App permission vs. clear the retry-cap flag and queue a manual
  run). The entry SHALL clear when `clear_runner_retry_abandonment!` runs
  (called by `RunAgentActivity#clear_issue_runner_retry_abandonment` after a
  successful manual run) or when the underlying GitHub issue closes;
  `Inbox::Count`'s cached badge SHALL invalidate on
  `runner_retry_abandoned_at` transitions into and out of the lane via
  `saved_change_to_runner_retry_abandoned_at?` joining
  `Issue#inbox_count_cache_invalidation_needed?`, the same pattern
  `saved_change_to_manual_review_started_at?` already follows for
  `manual_review`. The detail pane SHALL also expose an inline
  `button_to` ("Re-enable") that posts to
  `clear_retry_abandonment_project_agent_runs_path(issue_id: …)` with
  a hidden `return_to: inbox_path(kind: retry_limited)` field and
  `turbo_frame: "_top"`, so the operator can clear
  `runner_retry_abandoned_at` / `runner_retry_abandon_reason` without
  leaving the inbox — matching the `unblock_escalation` and
  `resume_manual_review` patterns `OPERATOR-INBOX-002C` / `002D`
  already follow. The action SHALL authorize `:run_agent?` and refuse
  the request when the issue is not currently flagged
  (`runner_retry_abandoned_at` nil), so a stale page or repeated click
  after the flag already cleared never silently no-ops; on success it
  SHALL redirect back to `safe_return_target`, the badge cache SHALL
  invalidate via `bump_inbox_cache_version` on
  `saved_change_to_runner_retry_abandoned_at?` (the same callback the
  auto-clear path follows), and the entry SHALL disappear from the
  lane on the next render. The Inbox nav filter and `valid_inbox_kind`
  SHALL accept `retry_limited` alongside the existing kinds.
  *Code:* `app/services/inbox/queue.rb`, `app/services/inbox/count.rb`,
  `app/models/issue.rb`,
  `app/controllers/dashboard_controller.rb`, `app/views/dashboard/show.html.erb`,
  `app/controllers/projects/agent_runs_controller.rb`,
  `app/views/dashboard/_inbox_list.html.erb`,
  `app/views/dashboard/_inbox_detail.html.erb`,
  `app/views/dashboard/_inbox_detail_retry_limited.html.erb`,
  `app/views/inbox/index.html.erb`,
  `config/routes.rb`.
  *Test:* `spec/services/inbox/queue_spec.rb`, `spec/services/inbox/count_spec.rb`,
  `spec/requests/dashboard_spec.rb`, `spec/requests/inbox_spec.rb`,
  `spec/requests/agent_runs_spec.rb`.

- [x] **OPERATOR-INBOX-002F** — When an issue or pull request re-enters the
  `retry_limited` Inbox lane after its retry abandonment has been cleared, the
  system SHALL retain and increment its abandonment count, and SHALL show
  `count - 1` as a "×N returns" badge in both the queue row and detail pane
  (the first abandonment has no badge) without changing the existing
  Push Blocked / Retry Cap visual distinction. An operator with interactive
  chat access SHALL be able to open an investigation chat from that detail
  pane. The system SHALL reuse one active chat per user and retry-limited Inbox
  item, link it to the issue or pull request, title it with the repository,
  GitHub number, and abandonment reason, and make the queue metadata (including
  the same `count - 1` return count) and recent run output available through
  the explicit Inbox chat-context sections.
  *Code:* `app/models/issue.rb`, `app/services/inbox/open_interactive_chat.rb`,
  `app/services/inbox/chat_context.rb`,
  `app/views/dashboard/_inbox_list.html.erb`,
  `app/views/dashboard/_inbox_detail_retry_limited.html.erb`.
  *Test:* `spec/models/issue_spec.rb`,
  `spec/services/inbox/open_interactive_chat_spec.rb`,
  `spec/services/inbox/chat_context_spec.rb`, `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-002G** — When `Issue#clear_runner_retry_abandonment!`
  runs — whether from the inbox's "Re-enable" action (`clear_retry_abandonment`)
  or automatically after a successful manual run
  (`RunAgentActivity#clear_issue_runner_retry_abandonment` for non-PR goals,
  `AgentRun#complete!` after PR publication for `create_pr`) — the system SHALL
  stamp `runner_retry_failure_window_reset_at` with the clear time, and
  `AgentRuns::IssueRunnerFailureHistory` SHALL exclude runner attempts recorded
  before that timestamp from the per-provider failure counts it computes (consumed by
  both `AgentRuns::IssueRunnerRetryCap` for retry-cap enforcement and
  `RunAgentActivity#apply_issue_aware_runner_ordering` for provider ordering).
  Without this, a cleared abandonment carries no new information: every
  provider is still over the (unreset) cap, so the very next auto-pick dispatch
  re-trips the cap on all of them and immediately re-abandons the issue,
  incrementing `runner_retry_abandonment_count` again — defeating an operator's
  explicit "try again" without ever gathering a new result (#4092). The
  automatic-clear path is unaffected in practice: it only runs after a
  successful run, which necessarily post-dates the stamped reset time, so that
  run's own (successful) attempt is never excluded by the new lower bound.
  *Code:* `app/models/issue.rb`, `app/services/agent_runs/issue_runner_failure_history.rb`.
  *Test:* `spec/models/issue_spec.rb`,
  `spec/services/agent_runs/issue_runner_failure_history_spec.rb`,
  `spec/services/agent_runs/issue_runner_retry_cap_spec.rb`,
  `spec/requests/agent_runs_spec.rb`.

- [x] **OPERATOR-INBOX-002H** — When an open issue carries terminal
  closeout evidence (an authoritatively linked merged PR, or an agent-declared
  no-code-required outcome) that keeps it out of auto-pick regardless of
  `paid_state` (`EAGER-QUEUE-011` / `AUTO-PICK-QUEUE-004`), and its project is
  within the operator's authorized Inbox visibility (`INBOX-FOUNDATION-006` —
  account isolation plus owner visibility, independent of automatic
  work-selection eligibility; the same scope every other inbox kind uses),
  and the issue holds no explicit operator
  state of its own (not paused, not skip/needs-input labeled, not in
  `needs_input`/`manual_review`, not retry-abandoned, no work in flight, not
  already resolved-complete against the current evidence generation), the
  system SHALL expose it as a `partial_closeout` inbox entry showing the
  source PR/run links, the recorded completion outcome, unresolved
  prerequisites, and the exact reason automatic continuation cannot proceed,
  with authorized recovery actions (request continuation, resolve complete,
  prerequisite guidance) as specified by the owning segment
  [`partial-closeout-recovery`](../partial-closeout-recovery/partial-closeout-recovery-specs.md)
  (`PARTIAL-CLOSEOUT-001`…`PARTIAL-CLOSEOUT-009`, #4120).
*Code:* `app/services/inbox/queue.rb`, `app/services/inbox/count.rb`,
`app/services/issues/closeout_status.rb`,
`app/services/issues/stalled_closeout_projection.rb`,
`app/views/dashboard/_inbox_detail_partial_closeout.html.erb`,
`app/controllers/projects/agent_runs_controller.rb`.
*Test:* `spec/services/inbox/queue_spec.rb`, `spec/services/inbox/count_spec.rb`,
`spec/services/issues/stalled_closeout_projection_spec.rb`,
`spec/requests/projects/issue_continuations_spec.rb`.

- [x] **OPERATOR-INBOX-002J** — When an open pull request carries the
  `paid-tests-ready-for-review` label (the TDD red-phase gate applied by
  test-writing runs per
  [`tdd-test-review-prs`](../tdd-test-review-prs/tdd-test-review-prs-design.md))
  while its `pr_review_phase` is `draft` or `restarted`, and its project is
  within the operator's authorized Inbox visibility (`INBOX-FOUNDATION-006` —
  account isolation plus owner visibility, independent of automatic
  work-selection eligibility; the same scope every other inbox kind uses —
  this entry is deliberately visible even when the project's `auto_pick_enabled`
  is `false`, #4221), the system SHALL expose that pull request as a
  `test_review_pending` inbox entry explaining that the proposed tests wait on
  a human test-review verdict before implementation may begin (strict-TDD
  projects wait for that human by design; `ScanPaidPrsActivity#scan_tdd_draft_pr`
  returns nil while the label waits), with a direct action link to the pull
  request — the review surface itself; there is no implementation diff yet
  (#4212). The lane SHALL derive from the label via jsonb containment on
  `labels`, independent of `paid_state` (the same state-agnostic derivation
  shape `retry_limited` uses), so the entry SHALL clear the moment a verdict
  label (`paid-tests-approved` / `paid-test-changes-requested`) replaces the
  ready-for-review label via
  `ScanPaidPrsActivity#sync_tdd_test_review_verdict!` or
  `Tdd::ReturnToTestReview`, when the pull request leaves `draft`/`restarted`,
  or when it closes on GitHub. `waiting_since` SHALL approximate the wait with
  the pull request's `github_updated_at` (GitHub bumps it when the label
  lands, so it post-dates the true gate start at worst by being newer); queue
  listing SHALL NOT make per-entry GitHub API calls to resolve the exact label
  timestamp. `Inbox::Count`'s cached badge SHALL include the lane, and
  `Issue#inbox_count_cache_invalidation_needed?` SHALL include a
  `saved_change_to_labels?` condition for pull requests — this is the first
  label-derived lane, so unlike the column-derived lanes it needs its own
  condition (`merge_approval_candidate_state_changed?` already covers the
  phase and github_state transitions). The Inbox nav filter and empty-state
  copy SHALL name the lane.
  *Code:* `app/services/inbox/queue.rb`, `app/services/inbox/count.rb`,
  `app/models/issue.rb`,
  `app/views/dashboard/_inbox_detail_test_review_pending.html.erb`,
  `app/views/inbox/index.html.erb`.
  *Test:* `spec/services/inbox/queue_spec.rb`, `spec/services/inbox/count_spec.rb`,
  `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-003** — When the inbox renders on desktop, the system
  SHALL show the queue list and selected detail at the same time once the
  selected detail loads asynchronously; on
  mobile, the system SHALL support a master-detail flow where the member route
  opens the detail pane with a path back to the list. The two panes SHALL
  render through the shared
  [`list-detail-layout`](../list-detail-layout/list-detail-layout-specs.md)
  shell (`LIST-DETAIL-001`, `LIST-DETAIL-002`), so a future change to the
  shared pane proportions, breakpoint, gap, pane chrome, empty state, or
  active-row treatment lands in one place. The Inbox's mobile master-detail
  flow (`inbox-master-detail` controller, route-based member pane) is
  feature-specific; the shared pattern encodes layout only. Selecting a queue
  row SHALL target the `inbox-detail` Turbo Frame and advance browser history,
  so only detail content is replaced, the list retains its DOM and scroll
  position, and the existing controller applies the selected-row treatment.
  A direct member-route visit SHALL continue to render the complete page for
  deep links and mobile navigation.
  *Code:* `app/controllers/inbox_controller.rb`,
  `app/views/inbox/index.html.erb`,
  `app/views/dashboard/_inbox_list.html.erb`,
  `app/views/dashboard/_inbox_detail.html.erb`,
  `app/views/shared/_list_detail_shell.html.erb`,
  `app/views/shared/_list_detail_empty_state.html.erb`,
  `app/helpers/master_detail_layout_helper.rb`,
  `app/javascript/controllers/inbox_master_detail_controller.js`.
  *Test:* `spec/requests/inbox_spec.rb`, `spec/system/dashboard_inbox_spec.rb`,
  `spec/helpers/master_detail_layout_helper_spec.rb`,
  `spec/system/inbox_chat_popup_spec.rb`.

- [x] **OPERATOR-INBOX-003A** — While the inbox page initializes, the inbox
  master-detail controller SHALL complete its Stimulus lifecycle without
  raising — including when Stimulus invokes its value-change callback before
  `connect()` and when `disconnect()` runs after an interrupted setup — so
  other controllers on the page, such as the global chat-popup button,
  still become interactive.
  *Code:* `app/javascript/controllers/inbox_master_detail_controller.js`.
  *Test:* `spec/system/inbox_chat_popup_spec.rb`.

- [x] **OPERATOR-INBOX-026** — When an operator selects an Inbox row, the
  browser SHALL advance to that row's canonical member URL while retaining the
  list DOM and scroll position where Turbo supports it. Browser Back and
  Forward SHALL restore the selected-entry route and detail consistently with
  active filters and the desktop/mobile master-detail layout. Every selected
  detail, including the asynchronously selected first entry whose collection
  URL remains visible, SHALL provide a visible, accessible **Copy link to this
  item** action that copies the canonical member URL, not a frame,
  supplement, or history URL. A direct copied URL SHALL resolve only through
  the existing tenant/owner visibility and actionable-entry checks; a resolved,
  removed, malformed, or unauthorized entry SHALL use the existing safe
  filtered-Inbox fallback.
  *Code:* `app/views/dashboard/_inbox_list.html.erb`,
  `app/views/dashboard/_inbox_detail.html.erb`,
  `app/javascript/controllers/inbox_master_detail_controller.js`.
  *Test:* `spec/system/inbox_navigation_spec.rb`,
  `spec/lib/inbox_master_detail_controller_node_harness_spec.rb`,
  `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-027** — When a selected Inbox detail renders, the
  system SHALL present every form action control and every explicitly
  designated navigational item action as an
  equivalent, keyboard-accessible affordance in a sticky action area directly
  below the detail header. Contextual reference links SHALL remain in the
  detail body and SHALL NOT be projected into the action area. The action area
  SHALL remain available while the desktop detail pane or mobile document
  scrolls, wrap without
  horizontal clipping on narrow viewports, including unbroken declaration
  URLs in the projected action and its original form control. A projected form action SHALL
  activate the original control, and a projected navigational action SHALL
  remain an anchor retaining its original navigation attributes, so existing
  endpoint, authorization, confirmation, loading, Turbo, native link, and
  success/error behavior remain unchanged. The control a lane designates with
  `data-inbox-primary-action` — the control that performs its decision brief's
  primary action — SHALL be projected as exactly one affordance with distinct
  filled primary styling while every other projected affordance keeps the
  neutral secondary styling, so a lane with several eligible controls still
  presents one visually clear primary action. Detailed fields and explanatory
  content SHALL remain in the detail body; an action that needs input SHALL
  retain the existing browser validation and focus behavior.
  *Code:* `app/views/dashboard/_inbox_detail.html.erb`,
  `app/javascript/controllers/inbox_actions_controller.js`.
  *Test:* `spec/system/dashboard_inbox_spec.rb`,
  `spec/lib/inbox_actions_controller_node_harness_spec.rb`,
  `spec/system/inbox_navigation_spec.rb`,
  `spec/views/dashboard/inbox_detail_navigation_intent_spec.rb`.

- [x] **OPERATOR-INBOX-004** — When a user approves, rejects, or revises a
  pending plan review from the inbox, the system SHALL signal the planning
  workflow through the existing Temporal bridge and SHALL redirect back to the
  inbox so the cleared entry no longer remains selected.
  *Code:* `app/controllers/plan_reviews_controller.rb`.
  *Test:* `spec/requests/plan_reviews_spec.rb`.

- [x] **OPERATOR-INBOX-005** — When the user reaches clarifying questions from
  the inbox queue, the system SHALL preserve the validated inbox return target
  and SHALL return to that inbox scope after the queue is exhausted.
  *Code:* `app/controllers/projects/clarifying_questions_controller.rb`.
  *Test:* `spec/requests/projects/clarifying_questions_spec.rb`.

- [x] **OPERATOR-INBOX-006** — When an actionable inbox entry has no waiting
  timestamp, the system SHALL keep the entry visible and SHALL render
  `Waiting —` in both the queue list and selected-entry detail instead of
  deriving an age or failing the inbox page.
  *Code:* `app/views/inbox/index.html.erb`,
  *Code:* `app/views/dashboard/_inbox_list.html.erb`,
  `app/views/dashboard/_inbox_detail.html.erb`.
  *Test:* `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-007** — When a clarifying-question inbox entry is backed
  by a pull request record, the system SHALL load that PR through the existing
  clarifying-questions controller, SHALL preserve the inbox answer flow and
  local needs-input clearing behavior, and SHALL render a distinct `PR` badge
  plus PR-aware GitHub link copy anywhere the inbox distinguishes issues from
  pull requests.
  *Code:* `app/controllers/projects/clarifying_questions_controller.rb`,
  `app/helpers/dashboard_helper.rb`,
  `app/helpers/issues_helper.rb`,
  `app/views/inbox/index.html.erb`,
  `app/views/dashboard/_inbox_list.html.erb`,
  `app/views/dashboard/_inbox_detail.html.erb`,
  `app/views/dashboard/_inbox_detail_clarifying_questions.html.erb`,
  `app/services/clarifying_questions/clear_needs_input.rb`.
  *Test:* `spec/requests/inbox_spec.rb`,
  `spec/requests/projects/clarifying_questions_spec.rb`,
  `spec/services/clarifying_questions/clear_needs_input_spec.rb`.

- [x] **OPERATOR-INBOX-008** — When a clarifying-question inbox entry is
  selected, the system SHALL render every question and answer field inline in
  the detail pane as a single one-page form; on successful submission the
  system SHALL auto-advance the detail pane to the next actionable entry in
  the operator's current scope (or the drained empty state); on a validation
  or GitHub-post failure the system SHALL redirect back into the same detail
  frame and SHALL repopulate the submitted answers from a one-shot flash so
  the operator does not retype them, bounded to a byte budget that keeps the
  serialized session cookie under its size ceiling.
  *Code:* `app/controllers/projects/clarifying_questions_controller.rb`,
  `app/views/dashboard/_inbox_detail_clarifying_questions.html.erb`.
  *Test:* `spec/requests/projects/clarifying_questions_spec.rb`.

- [x] **OPERATOR-INBOX-002I** — When any supported `Inbox::Queue::KINDS`
  entry renders in an Inbox detail pane, the system SHALL offer authorized
  contextual chat on desktop and mobile. The existing Answer in chat,
  Investigate in chat, and Change Intent Chat about this actions SHALL remain
  the sole chat action for their respective lanes; every other lane SHALL use
  the shared Chat about this action. Opening the action SHALL reuse the
  existing item-scoped session and SHALL not mutate the inbox item.
  *Code:* `app/services/inbox/chat_action.rb`,
  `app/views/dashboard/_inbox_chat_action.html.erb`,
  `app/services/inbox/open_interactive_chat.rb`.
  *Test:* `spec/services/inbox/chat_action_spec.rb`,
  `spec/services/inbox/open_interactive_chat_spec.rb`.

- [x] **OPERATOR-INBOX-009** — When a signed-in user opens `/inbox/:entry_id`
  for a stale or invalid entry in their current queue scope, the system SHALL
  redirect to `/inbox` with `303 See Other` instead of silently selecting the
  first available entry or returning a `404`.
  *Code:* `app/controllers/inbox_controller.rb`,
  `app/controllers/legacy_inbox_redirects_controller.rb`.
  *Test:* `spec/requests/inbox_spec.rb`, `spec/requests/dashboard_spec.rb`.

- [x] **OPERATOR-INBOX-010** — When a signed-in user views the main
  navigation (desktop or mobile), the system SHALL render Inbox as a
  top-level, unscoped nav item immediately after Dashboard and before
  Projects, SHALL NOT list it in the Insights dropdown, and SHALL render its
  unread-style count badge as a lazy Turbo Frame backed by a short-TTL,
  per-user cached count at `GET /inbox/count` so ordinary page renders never
  build `Inbox::Queue`. The cached count SHALL invalidate when an issue enters
  or leaves the needs_input queue, when a needs_input issue closes or reopens
  on GitHub, and on decomposition-decision writes (plan review creation and
  resolution). The badge SHALL count distinct actionable requests, exclude
  questionless rows, link to the unfiltered Inbox and expose the exact
  count in its accessible name. It SHALL hide at zero and use a compact
  indicator above 99. The unfiltered Inbox SHALL show its rendered total.
  Committed changes to cycle edges and membership SHALL invalidate the
  cached Inbox projection before the next badge or filter read.
  *Code:* `app/views/layouts/application.html.erb`,
  `app/controllers/inbox_controller.rb`, `app/services/inbox/count.rb`,
  `app/services/dashboard/cache_version.rb`, `app/models/issue.rb`,
  `app/services/orchestration/decomposition_decisions/log.rb`,
  `app/views/inbox/count.html.erb`, `app/views/inbox/_count_badge.html.erb`,
  `app/views/shared/_navigation_badge.html.erb`.
  *Test:* `spec/requests/navigation_spec.rb`, `spec/requests/inbox_spec.rb`,
  `spec/services/inbox/count_spec.rb`.

- [x] **OPERATOR-INBOX-011** — When a clarifying-question inbox entry is
  selected, the system SHALL render the agent-authored context that
  surrounded the numbered questions in the latest enhancement comment
  alongside the answer form: the "Current Context" section plus the prose
  that introduced the `## Clarifying questions` heading (the "preamble").
  The context SHALL be surfaced via `ClarifyingQuestions::Load#context_markdown`
  in a separate lazy Turbo Frame, fetching comments once per supplementary
  request, SHALL flow through `Inbox::Queue::Entry#context_markdown`,
  and SHALL be exposed through `shared/markdown_text` rendered in block
  mode so paragraphs and lists keep their structure. The context SHALL use a
  native `<details>` disclosure on every viewport so the question and answer
  control remain together and first; it remains keyboard and screen-reader
  accessible. When the
  comment body cannot be fetched (missing GitHub credential, transient
  GitHub failure, or the questions came from a local `needs_input_questions`
  snapshot rather than a fetched comment), the system SHALL hide the panel
  gracefully and keep the existing "open on GitHub" link so the operator
  can still consult the comment directly.
  *Code:* `app/services/clarifying_questions/context.rb`,
  `app/services/clarifying_questions/load.rb`,
  `app/services/inbox/queue.rb`,
  `app/views/dashboard/_inbox_detail_clarifying_questions.html.erb`,
  `app/views/shared/_markdown_text.html.erb`,
  `app/javascript/controllers/markdown_text_controller.js`.
  *Test:* `spec/services/clarifying_questions/context_spec.rb`,
  `spec/services/clarifying_questions/load_spec.rb`,
  `spec/services/inbox/queue_spec.rb`, `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-025** — When the Inbox renders a clarifying question,
  it SHALL normalize either a structured payload or a legacy string without
  guessing a product answer from prose. It SHALL show the concise question and
  answer choices first, show a Paid recommendation only when the payload has
  evidence references, and place rationale, examples, and references in a
  collapsed native disclosure. The existing answer submission, freeform path,
  issue/PR support, trusted-comment admission, progress, and reassessment
  contracts SHALL retain their current question-text identity.
  A structured payload's `choice_type` SHALL determine its answer-control and
  validation semantics without relying on a comment reload.
  *Tests:* `spec/services/clarifying_questions/question_payload_spec.rb`,
  `spec/requests/inbox_spec.rb`, `spec/requests/projects/clarifying_questions_spec.rb`.
  *Code:* `app/services/clarifying_questions/question_payload.rb`,
  `app/views/dashboard/_inbox_clarifying_answer_form.html.erb`,
  `app/controllers/projects/clarifying_questions_controller.rb`.

- [x] **OPERATOR-INBOX-012** — When a clarifying question carries strict
  choice markers (ISSUE-ENHANCEMENT-018), every answer surface — the inbox
  detail pane, the standalone `clarifying_questions#show` page (which also
  serves the needs-input dashboard flow), SHALL render a click-to-answer
  widget from ONE shared partial backed by `ClarifyingQuestions::Choices`:
  native `<input type="radio">` (single) or `<input type="checkbox">`
  (multi) inputs visually styled as segmented buttons with touch-friendly
  tap targets, an always-present "Other" option, and a detail textarea that
  becomes required when "Other" is selected. Questions whose parsed choices
  are `nil` SHALL render the existing textarea-only widget unchanged. The
  form SHALL keep submitting the same `questions[]` / `answers[]` params
  with unmutated question strings; each choice answer SHALL be composed
  client-side into a hidden `answers[]` input as human-readable lines —
  `Label (text)` per selection, `Other: …` for the escape hatch, and an
  appended `Details: …` line when detail text is present — so the posted
  comment still round-trips `AnswerPairs.parse` /
  `AnswerPairs.questions_match?`. The server SHALL NOT trust the composed
  strings: it SHALL re-parse each question with
  `ClarifyingQuestions::Choices` and reject (ArgumentError alert redirect,
  no GitHub post) answers whose selections are not offered options or a
  specified "Other", while skipping validation for questions whose parser
  result is `nil`. Pending-answer prefill after a failure redirect SHALL
  re-select the chosen pills and repopulate the detail textarea from the
  serialized answer instead of dumping the serialized answer into a
  textarea (#3894).
  *Code:* `app/views/projects/clarifying_questions/_answer_field.html.erb`,
  `app/views/dashboard/_inbox_detail_clarifying_questions.html.erb`,
  `app/views/projects/clarifying_questions/show.html.erb`,
  `app/services/clarifying_questions/choice_answers.rb`,
  `app/controllers/projects/clarifying_questions_controller.rb`,
  `app/javascript/controllers/clarifying_choice_controller.js`.
  *Test:* `spec/services/clarifying_questions/choice_answers_spec.rb`,
  `spec/services/clarifying_questions/answer_pairs_spec.rb`,
  `spec/requests/projects/clarifying_questions_spec.rb`,
  `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-013** — When a clarifying-questions answer form is
  rendered — both the inbox detail pane (`clarifying_questions` and
  `manual_review` lanes) and the standalone
  `Projects::ClarifyingQuestionsController#show` wizard — the system SHALL
  render an additional optional freeform textarea at the bottom of the form,
  labeled for cross-cutting context that does not fit any single question
  (#3955). The field SHALL be optional (no `required` attribute), SHALL NOT
  be tied to any individual question, and SHALL be empty by default. On
  submit, the controller SHALL pass a stripped `freeform_note` (nil when
  blank) to `ClarifyingQuestions::SubmitAnswers`; the service SHALL only emit
  a `<!-- paid:clarifying-answers:freeform-notes -->` section in the posted
  GitHub comment when the note is non-blank, and SHALL NOT block submission
  when it is blank. The marker also acts as the regex boundary that stops
  `ClarifyingQuestions::AnswerPairs::QUESTION_ANSWER_PATTERN` from folding
  the notes block into the last Q/A answer — the pattern recognises `\n<!--`
  in addition to its existing `\n\n**Q` / `\z` terminators. On validation or
  GitHub-post failure from the inbox pane, the freeform note SHALL be
  repopulated from a one-shot flash (`inbox_pending_freeform_notes`,
  keyed by issue id, byte-capped to
  `MAX_PENDING_FREEFORM_NOTE_BYTES` to keep the session cookie within its
  ceiling) so the operator does not retype it.
  *Code:* `app/views/projects/clarifying_questions/show.html.erb`,
  `app/views/dashboard/_inbox_clarifying_answer_form.html.erb`,
  `app/controllers/projects/clarifying_questions_controller.rb`,
  `app/services/clarifying_questions/submit_answers.rb`,
  `app/services/clarifying_questions/answer_pairs.rb`.
  *Test:* `spec/requests/projects/clarifying_questions_spec.rb`,
  `spec/services/clarifying_questions/submit_answers_spec.rb`,
  `spec/services/clarifying_questions/answer_pairs_spec.rb`.

- [x] **OPERATOR-INBOX-014** — When a `ChangeIntent` record is in `draft` or
  `requested_changes` status and the operator has visibility on its project,
  the system SHALL surface it as a `change_intent_draft` Inbox entry, sharing
  the same master-detail shell every other lane uses. The Inbox nav filter
  (`KINDS` in `Inbox::Queue`) and `valid_inbox_kind` SHALL accept
  `change_intent_draft`, the empty-state copy SHALL name the new lane, and the
  detail pane SHALL render the CIR's title, intent, behavior, constraints, and
  rejected alternatives alongside three actions: **Approve** (POST to
  `approve_project_change_intent_path`, which activates the record and indexes
  it into the knowledge pipeline via `ChangeIntents::Activate`),
  **Request changes** (POST to `request_changes_project_change_intent_path`
  with a reason — backstopped by `ChangeIntents::RequestChanges`, transitions
  to that state, stamps the reason and timestamp on the record, and keeps
  the entry actionable until a follow-up chat or MCP revision overwrites the
  draft and the operator re-approves), and **Chat about this** (POST to
  `inbox_interactive_chat_path`, opening the canonical interactive chat
  session via `Inbox::OpenInteractiveChat` so the operator can revise the
  draft conversationally). Approve, request-changes, and discard actions
  SHALL honour a `return_to` parameter scoped to `/inbox…` and fall back to
  the pre-inbox project page otherwise, keeping the bell/notification
  surface untouched. `Inbox::Count`'s cached badge SHALL invalidate on
  transitions into and out of the lane via the model's
  `after_commit :bump_inbox_cache_version` callback, the same pattern
  `OPERATOR-INBOX-002D` / `002E` already follow for `manual_review` and
  `retry_limited`. The full contract lives at
  **CHANGE-INTENT-INBOX-001** in
  `docs/intent/change-intent-records/change-intent-records-specs.md`; this
  spec cross-references it from the Inbox lane register so the lane is
  discoverable alongside the other actionable surfaces.
  *Code:* `app/services/inbox/queue.rb`, `app/services/inbox/count.rb`,
  `app/views/dashboard/_inbox_detail_change_intent_draft.html.erb`,
  `app/views/inbox/index.html.erb`, `app/controllers/projects/change_intents_controller.rb`.
  *Test:* `spec/services/inbox/queue_spec.rb`,
  `spec/services/inbox/count_spec.rb`, `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-015** — When a signed-in operator requests the
  `inbox-detail` Turbo Frame, the system SHALL resolve only the requested
  entry using its lane's current visibility, admission, and active filters,
  render only the detail frame, and avoid building other lanes or filter
  availability. Missing, malformed, resolved, or unauthorized entries SHALL
  redirect to the filtered Inbox as a full-page navigation so the queue and
  empty state refresh without a missing-frame error. Opening an Inbox chat
  SHALL revalidate membership with the same targeted lookup rather than
  rebuilding other lanes. Chat creation SHALL perform exactly one targeted
  lookup immediately before it acts, so an entry that leaves the queue cannot
  open or resume a chat and the controller does not repeat the lookup.
  *Test:* `spec/requests/inbox_spec.rb`,
  `spec/services/inbox/open_interactive_chat_spec.rb`,
  `spec/services/inbox/queue_spec.rb`.

- [x] **OPERATOR-INBOX-016** — When the system renders an unfiltered Inbox,
  it SHALL derive filter availability from the entries already built for
  that request and reuse a partial-closeout entry's computed status and
  evidence when rendering its detail and assessment. Closeout candidate
  discovery SHALL batch visible projects, eligibility checks SHALL restrict
  their scope to closeout candidates without bypassing admission guards,
  prerequisites SHALL be read once per status, and assessment reads SHALL
  exclude unrelated agent-run payloads such as transcripts.
  *Test:* `spec/services/inbox/availability_spec.rb`,
  `spec/services/issues/stalled_closeouts_spec.rb`,
  `spec/services/issues/closeout_status_spec.rb`,
  `spec/services/partial_closeouts/assessment_spec.rb`,
  `spec/services/automation/strategies/auto_pick/default_candidate_source_spec.rb`.

- [x] **OPERATOR-INBOX-017** — When an Inbox detail needs GitHub-only
  context or an enhancement-comment link, the system SHALL load that
  supplementary content in a separate lazy Turbo Frame so the queue and
  local detail actions render without waiting for GitHub. The supplementary
  request SHALL recheck entry visibility and lane membership and render an
  empty frame if the entry is no longer available.
  *Test:* `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-025** — When an operator opens the Inbox collection,
  the system SHALL return the list and filters without constructing a
  selected detail, then fetch the first detail asynchronously through an
  eager Turbo Frame using the same filtered member route. Opening another row
  SHALL replace any in-flight first-detail request. When a detail renders,
  it SHALL return its local actions without waiting for action history; a
  separate lazy Turbo Frame history request SHALL start when the history
  section enters the viewport and recheck entry visibility and membership.
  Read-only history MAY use a short-lived per-subject Rails cache; new
  Paid-owned history writes SHALL invalidate that item's cache, while
  authorization and actionable state
  SHALL always be read from current records.
  *Test:* `spec/requests/inbox_spec.rb`,
  `spec/services/inbox/action_history_spec.rb`,
  `spec/services/inbox/merge_assessment_history_recorder_spec.rb`.

- [x] **OPERATOR-INBOX-018** — When reconciliation leaves an actionable
  traceability finding after structural matching, the Inbox SHALL explain in
  plain language whether it is missing linkage, potentially missing/partial
  work, stale metadata, or unavailable coverage. It
  SHALL show the pinned artifact/revision, last successful coverage, cited
  evidence and a direct GitHub link, and SHALL state that missing links do
  not prove missing implementation and closed work does not prove delivery.
  An authorized operator SHALL be able to link an existing project issue,
  repair stale document links through a focused design PR, defer, dismiss/not-applicable, or recheck with a required reason where a
  decision is made. The write SHALL verify the pinned revision and project
  ownership, retain actor/provenance, remove the item from the unassigned
  queue without claiming a repair, and remain pending until reconciliation
  verifies resolution. Unavailable coverage SHALL offer access/retry guidance
  instead of a new-implementation recommendation. Chat is optional and does
  not substitute for the decision workflow. The API SHALL expose the same
  authorized resolution operation and resulting decision state.
  *Code:* `DesignArtifactFindings::Resolve`,
  `DesignArtifactFindingsController`,
  `Api::V1::DesignArtifactFindingsController`,
  `app/views/dashboard/_inbox_detail_traceability_gap.html.erb`.
  *Test:* `spec/services/design_artifact_findings/resolve_spec.rb`,
  `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-019** — When a `feature_decision` entry belongs to a
  confidence-driven feature, the Inbox queue, count, availability matrix,
  detail, and supported API SHALL share its policy-specific admission result.
  The entry SHALL appear only for a concrete recorded human decision and SHALL
  name its answer-or-direction recovery action; assessment progress,
  investigations, dependency waits, and scoped readiness alone SHALL NOT make
  it actionable. The detail SHALL not render Mark approved or an equivalent
  whole-feature approval action.
  *Test:* `spec/services/inbox/queue_spec.rb`,
  `spec/services/inbox/feature_decision_summary_spec.rb`,
  `spec/serializers/api/v1/inbox_entry_serializer_spec.rb`,
  `spec/views/dashboard/inbox_detail_feature_decision_partial_spec.rb`.

- [x] **OPERATOR-INBOX-021** — When a shared planning decision is actionable,
  the Inbox detail and supported API SHALL project the existing deterministic
  feature-decision readiness assessment with the open decision, its exact
  affected design claim, linked held tasks, current design-PR revision(s), and
  the policy-specific next action. This projection SHALL use one feature
  identity for all linked tasks, SHALL not manufacture approval for
  confidence-driven delivery, and SHALL remain read-only: a response still
  flows through the canonical decision service and re-evaluates readiness.
  *Code:* `app/services/inbox/feature_decision_context.rb`,
  `app/views/dashboard/_inbox_detail_feature_decision.html.erb`,
  `app/serializers/api/v1/inbox_entry_serializer.rb`.
  *Test:* `spec/services/inbox/feature_decision_context_spec.rb`,
  `spec/serializers/api/v1/inbox_entry_serializer_spec.rb`,
  `spec/views/dashboard/inbox_detail_feature_decision_partial_spec.rb`,
  `spec/lib/committee/drivers_mobile_inbox_contract_spec.rb`.

- [x] **OPERATOR-INBOX-022** — When an issue-backed Inbox lane needs project
  predicates or project ordering, it SHALL join `projects` for those SQL
  operations and preload its project records in a separate query. The issue
  result rows SHALL NOT repeat project audit history or other `projects`
  payloads. This applies to the clarifying-question, manual-review,
  retry-limited, test-review-pending, merge-approval, and intent-conformance
  lanes without changing their visibility, ordering, or admission rules.
  The feature-decision lane SHALL retain its project authorization join and
  separately batch-preload project records and readiness associations, without
  joining the readiness collections into its feature rows or repeating project
  audit payloads. Its visibility, ordering, and actionability SHALL remain unchanged.
  *Code:* `app/services/inbox/queue.rb`,
  `app/services/inbox/merge_approval.rb`,
  `app/services/inbox/intent_conformance.rb`.
  *Test:* `spec/services/inbox/queue_spec.rb`.

- [x] **OPERATOR-INBOX-020** — The traceability-gap Inbox lane, its badge
  count, filter availability, detail and direct-link access, and the supported
  API surfaces SHALL share one actionability rule with reconciliation and the
  persisted findings: only findings implying a concrete human action —
  missing_tree, partial_tree, stale_metadata, and unverifiable
  coverage/access failures — belong in the lane. Informational deferred-state
  findings (intentionally draft, deferred, superseded, or historical
  artifacts) SHALL be retained durably for inspection but SHALL NOT appear in
  the lane list, badge, filters, or supported API action listings, and their
  direct links SHALL stop resolving, merely because those artifact statuses
  were discovered; any separate concrete human decision on such an artifact
  SHALL surface through its existing action path with operator decisions,
  revalidation semantics, tenant authorization, and provenance preserved.
  Genuinely unavailable coverage SHALL be presented as an access/coverage
  problem — naming the known cause and the recovery action in list, detail,
  and API summaries — never as a claim that implementation or a work tree is
  missing, and SHALL remain actionable regardless of any disabled project
  phase. Artifact state transitions SHALL reconcile through the persistence
  contract: a draft/superseded artifact that becomes actionable re-enters the
  lane, an actionable artifact that becomes informational leaves it, and
  repeated reconciliation or revision refresh SHALL NOT resurrect unchanged
  informational items, erase findings, or discard operator decisions. Affected
  Inbox caches SHALL invalidate without bulk-dismissing genuine unknown or
  missing-tree findings.
  *Code:* `app/models/design_artifact_finding.rb`,
  `app/services/inbox/queue.rb`, `app/services/inbox/count.rb`,
  `app/services/inbox/availability.rb`,
  `app/services/inbox/phase_ownership.rb`,
  `app/serializers/api/v1/inbox_entry_serializer.rb`,
  `app/controllers/api/v1/design_artifact_findings_controller.rb`.
  *Test:* `spec/models/design_artifact_finding_spec.rb`,
  `spec/services/inbox/queue_spec.rb`, `spec/services/inbox/count_spec.rb`,
  `spec/services/inbox/availability_spec.rb`,
  `spec/services/inbox/phase_ownership_spec.rb`,
  `spec/serializers/api/v1/inbox_entry_serializer_spec.rb`,
  `spec/requests/inbox_spec.rb`,
  `spec/requests/api/v1/design_artifact_findings_spec.rb`.

- [x] **OPERATOR-INBOX-027** — When an actionable Inbox entry is listed,
  selected, requested through the supported API, or opened in contextual chat,
  the system SHALL use one deterministic decision-brief projection that names
  agreed intent from its linked approved feature record when available, its
  source and current approved revision, distinct repository context, change,
  exact decision/action, recommendation when its
  structured evidence supports one, waiting work, primary action, and the
  next state. The default view SHALL keep questions separate from explanation
  and omit raw technical identifiers. If evidence cannot support a
  recommendation, the projection SHALL disclose that uncertainty and ask one
  focused question. When no linked approved feature intent exists, the
  projection SHALL disclose unavailable intent and SHALL NOT present the queue
  item title as a project goal. When several current approved feature intents
  are linked to one work item, the projection SHALL preserve every linked
  approved intent with its source and approved revision and SHALL NOT select
  an authoritative goal by approval recency. The HTML brief SHALL keep raw
  approved revision identifiers behind a collapsed, keyboard-accessible
  disclosure while keeping every agreed goal
  and its source visible. API and chat SHALL retain the complete revision
  data. The projection SHALL derive only from current structured
  state and evidence and SHALL not call an LLM while rendering. The HTML list
  SHALL calculate only its decision/change summary without resolving
  recommendations. API and MCP list serialization SHALL preserve the full
  decision brief and batch local partial-closeout prerequisite reads only for
  entries in the returned page, without preloading them for the whole queue.
  *Code:* `app/services/inbox/decision_brief.rb`,
  `app/views/dashboard/_inbox_decision_brief.html.erb`,
  `app/serializers/api/v1/inbox_entry_serializer.rb`,
  `app/services/inbox/chat_context.rb`.
  *Test:* `spec/services/inbox/decision_brief_spec.rb`,
  `spec/serializers/api/v1/inbox_entry_serializer_spec.rb`,
  `spec/services/inbox/chat_context_spec.rb`, `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-028** — When an operator lists only
  `clarifying_questions` Inbox entries, the collection SHALL paginate before
  retaining entry payloads. It SHALL preserve the lane's waiting order,
  authorized project visibility, personal removals, phase relevance, and
  allowlisted search behavior across every reachable page. A deep page MAY
  scan preceding lightweight candidates, but SHALL retain at most one fixed
  candidate batch plus the rendered page; it SHALL NOT construct and slice the
  complete queue. Crafted page input SHALL not widen project visibility, and a
  page past the end SHALL retain navigation to actionable work.
  *Code:* `app/services/inbox/clarifying_question_page.rb`,
  `app/services/inbox/scope.rb`, `app/controllers/inbox_controller.rb`.
  *Test:* `spec/services/inbox/clarifying_question_page_spec.rb`,
  `spec/requests/inbox_spec.rb`.

- [x] **OPERATOR-INBOX-029** — When an authorized operator records that a
  retained layered-verification finding has been independently verified
  repaired, the Inbox, scoped bearer API, and MCP SHALL invoke the same
  revision-bound resolution command and expose matching list/count state. The
  command SHALL retain the evidence and rationale that justified each action in
  an append-only resolution history, so resolving a recurrence appends a new
  receipt without discarding earlier repair audit history. It SHALL refuse
  stale source or code scope and incomplete/failed acceptance evidence, and
  leave canonical-intent approval on its separate workflow.
  *Code:* `Inbox::ResolveVerifiedLayeredVerificationFinding`,
  `InboxController`, `Api::V1::InboxController`,
  `Tools::ResolveVerifiedLayeredVerificationFinding`.
  *Test:* `spec/services/inbox/resolve_verified_layered_verification_finding_spec.rb`,
  `spec/requests/inbox_spec.rb`, `spec/requests/api/v1/inbox_spec.rb`,
  `spec/mcp/tools/resolve_verified_layered_verification_finding_spec.rb`.
- [x] **OPERATOR-INBOX-030** — When a no-output run is technically blocked by
  an existing owner or external prerequisite, Inbox and its API projection
  SHALL render the persisted prerequisite and release condition as an
  `action_required` remediation item, rather than a clarifying-question entry,
  duplicate badge count, or retry instruction. Superseded questions and notifications
  SHALL leave their old lanes while pauses and explicit human-review holds remain
  intact. A genuine unresolved product question SHALL remain
  in the clarifying-question lane.
  *Tests:* `spec/requests/api/v1/inbox_spec.rb`,
  `spec/temporal/activities/handle_no_output_issue_run_activity_spec.rb`.
  *Code:* `app/services/inbox/queue.rb`,
  `app/serializers/api/v1/inbox_entry_serializer.rb`,
  `app/temporal/activities/handle_no_output_issue_run_activity.rb`.

- [x] **OPERATOR-INBOX-031** — When source-closure recovery remains
  unscheduled or blocked on an original run, Paid SHALL reuse the blocking
  `action_required` notification lane with the original run and pinned revision,
  technical blocker, responsible work, and verifiable release condition. Repeat
  observations SHALL deduplicate, a changed stop SHALL update the same entry,
  and a scheduled, claimed, or completed recovery SHALL resolve it. The entry
  SHALL preserve tenant visibility and SHALL NOT create a human-review hold or
  authorize replacement coding. A bounded periodic reconciliation SHALL surface
  unchanged parked records that predate the lifecycle callback.
  *Code:* `app/services/partial_closeouts/source_closure_recovery_inbox.rb`,
  `app/jobs/partial_closeout_projection_reconciliation_sweep_job.rb`,
  `app/services/notifications/publish.rb`, `app/services/inbox/queue.rb`.
  *Test:* `spec/services/partial_closeouts/source_closure_recovery_inbox_spec.rb`,
  `spec/jobs/partial_closeout_projection_reconciliation_sweep_job_spec.rb`,
  `spec/requests/inbox_spec.rb`.
