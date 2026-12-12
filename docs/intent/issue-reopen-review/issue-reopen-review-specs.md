# EARS Specs: Issue Reopen Review

- [x] **ISSUE-REOPEN-REVIEW-001** - When GitHub synchronization observes a
  non-pull-request issue transition from closed to open, the system SHALL place
  the issue in manual review with a reopen-review reason unless the same-scope
  producer evidence in ISSUE-REOPEN-REVIEW-006 applies, and the system SHALL
  not let an automated completion path overwrite that pending review.
  *Tests:* `spec/services/issues/upsert_from_github_spec.rb`,
  `spec/temporal/activities/update_issue_with_pr_activity_spec.rb`.
  *Code:* `Issues::UpsertFromGithub`, `Issue#require_reopen_review!`,
  `Issue#complete_unless_reopen_review_pending!`, completion activities.

- [x] **ISSUE-REOPEN-REVIEW-002** - While a reopened issue has pending reopen
  review, the system SHALL prevent the chat issue-editing tool from closing it.
  *Tests:* `spec/mcp/tools/edit_issue_spec.rb`.
  *Code:* `Tools::EditIssue`.

- [x] **ISSUE-REOPEN-REVIEW-003** - When the chat issue-editing tool reopens an
  issue that GitHub currently reports as closed, it SHALL require explicit
  confirmation that the prior closure was reviewed and a non-blank reason from
  a caller authorized to manage issues. The tool SHALL consult GitHub state
  rather than relying on the local synchronization mirror.
  *Tests:* `spec/mcp/tools/edit_issue_spec.rb`.
  *Code:* `Tools::EditIssue`.

- [x] **ISSUE-REOPEN-REVIEW-004** - When the chat issue-editing tool reopens an
  issue that GitHub currently reports as closed, it SHALL persist the Paid user,
  time, and reason on the issue, record those details in the account audit trail,
  and place the issue in reopen review. Automatic issue selection SHALL remain
  state-neutral, while completion remains gated until the review is resolved.
  *Tests:* `spec/mcp/tools/edit_issue_spec.rb`,
  `spec/services/issues/upsert_from_github_spec.rb`.
  *Code:* `Tools::EditIssue`, `Issues::UpsertFromGithub`, `Issue`.

- [x] **ISSUE-REOPEN-REVIEW-005** - When an authorized operator resolves a
  pending reopen review, the system SHALL require a non-blank intent-validation
  reason bound to the current GitHub revision, record the actor, decision,
  reason, and revision in the account audit trail, and return the issue to
  normal admission without queueing an enhancement run. A stale revision or
  queued/running work SHALL leave the reopen-review hold in place. The
  dashboard, bearer Inbox API, and confirmed MCP/chat tool SHALL invoke the
  same resolution operation with the authenticated actor.
  *Tests:* `spec/services/issues/resolve_reopen_review_spec.rb`,
  `spec/requests/agent_runs_spec.rb`, `spec/requests/api/v1/inbox_spec.rb`,
  `spec/mcp/tools/resolve_reopen_review_spec.rb`.
  *Code:* `Issues::ResolveReopenReview`, `Projects::AgentRunsController`,
  `Api::V1::InboxController`, `Tools::ResolveReopenReview`.

- [ ] **ISSUE-REOPEN-REVIEW-006** - When a managed PgHero scanner reopens an
  issue with unchanged structurally recorded repair scope, synchronization SHALL
  retain its authenticated prior intent decision only with single-use producer
  evidence bound to the exact GitHub body and revision. It SHALL record the
  original decision and consumed publication in the audit trail, clear only
  the dedicated reopen hold, and create no run or continuation allowance.
  Changed scope, stale or missing evidence, legacy decisions without scope,
  untrusted issues, active work and unrelated manual holds SHALL retain normal
  review. Acceptance fulfillment SHALL preserve its requirement and source.
  *Tests:* `spec/services/issues/resolve_reopen_review_spec.rb`,
  `spec/models/account_activity_event_spec.rb`,
  `spec/models/pg_hero_overview_repair_spec.rb`,
  `spec/services/issues/upsert_from_github_repair_recurrence_spec.rb`.
  *Code:* `Issues::ResolveReopenReview`, `Issues::UpsertFromGithub`,
  `Issues::ReopenReviewEvidence`, `Development::PgHeroOverview::IssueFiler`,
  `PgHeroOverviewRepair`, `AccountActivityEvent`.
