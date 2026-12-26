# EARS Specs: Feature Approval

> Testable claims for the human-led feature operating mode from
> [RDR-066](../../rdrs/RDR-066-feature-intent-approval-lifecycle.md):
> the named profile and onboarding posture (#3872, `001`–`005`) and the
> feature-design decision flow and "Mark approved" action surfaced through
> the existing typed Inbox (#3864, `006`–`013`; see
> `docs/intent/inbox-foundation/`, `docs/intent/operator-inbox/`).
> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r FEATURE-APPROVAL-001`).

## Operating mode and onboarding

- [x] **FEATURE-APPROVAL-001** — When the human-led feature operating mode
  ships, the `operating_mode` column SHALL default to `standard` and reject
  unknown values, so no existing project is silently enrolled and new
  projects start unenrolled unless the mode is deliberately chosen.

- [x] **FEATURE-APPROVAL-002** — When the `human_led_feature_factory`
  configuration profile is applied, the project SHALL enter the human-led
  feature operating mode with `non_strict` TDD as the suggested
  test-review posture, and `auto_merge_mode` SHALL remain `off` unless the
  operator explicitly selects otherwise. The project-scoped profile SHALL
  NOT change the tenant-level `agent_settings.auto_continue` setting.

- [x] **FEATURE-APPROVAL-003** — When an operator adopts the profile with
  explicit auto-merge or TDD selections, the system SHALL apply those
  selections instead of the suggested defaults, so auto-merge and strict
  human test review remain independent project choices.

- [x] **FEATURE-APPROVAL-004** — When a new account reaches the
  configure-defaults onboarding step with a first project, onboarding SHALL
  propose the `human_led_feature_factory` posture with a reviewable
  settings plan and SHALL apply it only after the user accepts the
  proposal.

- [x] **FEATURE-APPROVAL-005** — When a project leaves the
  `human_led_feature_factory` operating mode, the system SHALL NOT release,
  enqueue, or otherwise mutate issue or run state; disabling the mode is a
  settings-only change and any held work stays held until explicitly
  migrated.

## Open decisions

- [x] **FEATURE-APPROVAL-006** — For approval-gated features, a `FeatureIntentDecision` of kind
  `question` SHALL record the prompt text and the design claim it affects,
  and SHALL stay `open` until a human resolves it with an answer, actor, and
  timestamp.
  *Tests:* `spec/models/feature_intent_decision_spec.rb`.
  *Code:* `app/models/feature_intent_decision.rb`.

- [x] **FEATURE-APPROVAL-007** — For approval-gated features, a `FeatureIntentDecision` of kind
  `inferred_decision` SHALL represent an AI-inferred assumption that requires
  explicit human confirmation before it counts as resolved; resolving it
  SHALL use the same `resolve!` path as a question.
  *Tests:* `spec/models/feature_intent_decision_spec.rb`.
  *Code:* `app/models/feature_intent_decision.rb`.

## Design PR tracking and staleness

- [x] **FEATURE-APPROVAL-008** — For approval-gated features, a `FeatureIntentDesignPr` SHALL track a
  linked design pull request's `head_sha` alongside a `reviewed_head_sha` —
  the head its open decisions/evidence were last generated against — and
  SHALL report `stale?` when the two diverge, so a commit landing after
  discovery is never silently approved on stale evidence. Only PRs where
  `required: true` block readiness; optional artifacts going stale does not.
  *Tests:* `spec/models/feature_intent_design_pr_spec.rb`,
  `spec/services/feature_intents/approval_readiness_spec.rb`.
  *Code:* `app/models/feature_intent_design_pr.rb`.

## Approval recording

- [x] **FEATURE-APPROVAL-009** — For approval-gated features, `FeatureIntent#record_approval!` SHALL
  transition the feature from `design_open`, `needs_decision`,
  `ready_for_approval`, or (to support refreshing a stale approval)
  `approved_waiting_for_merge` into `approved_waiting_for_merge`, and SHALL
  raise `FeatureIntent::InvalidTransitionError` from any other status
  (`released`, `revising`, `cancelled`, `discovering`).
  *Tests:* `spec/models/feature_intent_spec.rb`.
  *Code:* `app/models/feature_intent.rb`.

- [x] **FEATURE-APPROVAL-010** — For approval-gated features, recording an approval SHALL persist the
  approving user (`approved_by`), the timestamp (`approved_at`), and a
  snapshot of every linked design PR's exact head SHA at approval time
  (`approved_pr_heads`, keyed by PR number) — "approve the exact revision,"
  not a PR number alone.
  *Tests:* `spec/models/feature_intent_spec.rb`,
  `spec/services/feature_intents/mark_approved_spec.rb`.
  *Code:* `app/models/feature_intent.rb#record_approval!`.

## Readiness gate

- [x] **FEATURE-APPROVAL-011** — For approval-gated features, `FeatureIntents::ApprovalReadiness` SHALL
  report the feature intent not ready, with one blocker per failing check,
  when: the feature's `status` is not in `FeatureIntent::APPROVABLE_STATUSES`
  (mirrors `FeatureIntent#record_approval!`'s lifecycle guard so the Inbox
  entry, the detail view, and `MarkApproved` never disagree on which
  statuses accept an approval — `discovering` features show in the Inbox
  but are not approvable); any linked question is unresolved; any inferred
  decision is unconfirmed; any *required* design PR is stale
  (`FEATURE-APPROVAL-008`); or the cached acceptance-criteria clarity
  verdict (`criteria_clarity_state`) is not `clear`. The clarity verdict
  itself is an AI judgment (ZFC — `FeatureIntents::CriteriaClarityReview`,
  citing only trusted linked issues) computed out-of-band by
  `FeatureIntents::EvaluateCriteriaClarity`/`EvaluateCriteriaClarityJob` and
  cached on the record (AGD) so Inbox rendering never makes a live LLM call
  per entry; a never-evaluated (`pending`) or failed review fails closed as
  blocking, matching the RDR-066 rule that a structurally complete RDR is
  not necessarily decision-ready.
  *Tests:* `spec/services/feature_intents/approval_readiness_spec.rb`,
  `spec/services/feature_intents/criteria_clarity_review_spec.rb`,
  `spec/services/feature_intents/evaluate_criteria_clarity_spec.rb`.
  *Code:* `app/services/feature_intents/approval_readiness.rb`,
  `app/services/feature_intents/criteria_clarity_review.rb`,
  `app/services/feature_intents/evaluate_criteria_clarity.rb`,
  `app/jobs/feature_intents/evaluate_criteria_clarity_job.rb`.

## Authorization

- [x] **FEATURE-APPROVAL-012** — For approval-gated features, `FeatureIntents::MarkApproved` SHALL be the
  single choke point for recording an approval: it SHALL check
  `FeatureIntentPolicy#approve?` (any account owner/admin/member, or a
  narrower-role account user — e.g. a `viewer` — holding an explicit
  project role, mirroring `ProjectPolicy#manage_issues?`) and SHALL raise
  `NotAuthorizedError` for anyone else, then SHALL check
  `FeatureIntents::ApprovalReadiness` and SHALL raise `NotReadyError`
  (carrying the blockers) when not ready, before calling
  `FeatureIntent#record_approval!`. Both the Inbox action and any future
  direct-GitHub-merge reconciliation call through this same service, so "a
  direct human merge counts only after readiness and authorized-actor
  checks" (RDR-066) and the Inbox action never disagree on who can approve.
  `FeatureIntentsController#approve` additionally calls Pundit's `authorize`
  before invoking the service, and SHALL rescue
  `FeatureIntent::InvalidTransitionError` (defense in depth — readiness
  reports the same status rule, but a status change between render and
  action, or a caller bypassing the Inbox UI, can still surface it) into
  the same graceful "not ready" redirect the other rejection paths use.
  *Tests:* `spec/services/feature_intents/mark_approved_spec.rb`,
  `spec/policies/feature_intent_policy_spec.rb`,
  `spec/requests/feature_intents_spec.rb`.
  *Code:* `app/services/feature_intents/mark_approved.rb`,
  `app/policies/feature_intent_policy.rb`,
  `app/controllers/feature_intents_controller.rb`.

## Inbox surface

Approval-gated requirements in this section apply only to features whose
immutable delivery policy is `approval_gated`; confidence-driven delivery owns
its policy-specific Inbox projection in `CONFIDENCE-DELIVERY-016`.

- [x] **FEATURE-APPROVAL-020** — When an Inbox-authorized member declines an
  eligible feature proposal, including one in `discovering` with a pending
  clarity assessment, the system SHALL require a structured reason, optionally
  retain its replacement issue/PR/feature reference, record the actor and time,
  and transition the existing intent to `cancelled` without deleting its brief,
  links, design evidence, or approval history. The active Inbox and badge count
  SHALL remove it, while sync/reconciliation SHALL preserve the terminal state.
  Declining SHALL not close linked issues, cancel runs, release held work, or
  imply replacement implementation is complete. An authorized member SHALL be
  able to reopen a cancelled intent to held `discovering`. A membership-scoped
  feature-proposals surface SHALL retain background proposals for decline and
  cancelled proposals for authorized reopening, without adding either to the
  action Inbox. The feature-decision
  Inbox lane SHALL contain only approval-ready intents or intents with an open
  recorded human decision; pending automated assessment and background discovery
  alone are not human actions.
  *Tests:* `spec/requests/feature_intents_spec.rb`,
  `spec/services/inbox/queue_spec.rb`.
  *Code:* `app/models/feature_intent.rb`,
  `app/services/feature_intents/cancel.rb`,
  `app/services/feature_intents/reopen.rb`, `app/services/inbox/queue.rb`.

- [x] **FEATURE-APPROVAL-013** — For approval-gated features, `Inbox::Queue` SHALL expose a
  `feature_decision` entry for every approval-ready `FeatureIntent`, every intent
  with an open recorded human decision, and every `approved_waiting_for_merge`
  intent with a stale required design-PR head. Unlike every other
  Inbox kind, these entries SHALL use project-membership visibility
  (`FeatureIntentPolicy::Scope`, the same pattern as `plan_review_entries`)
  rather than the account+owner-scoped `scoped_projects` used by
  `INBOX-FOUNDATION-006`, so a feature-design decision stays visible and
  actionable to any project member with Inbox access — not just the
  project's owner — even on a planning project with auto-pick off (every
  other Inbox kind is also visible regardless of auto-pick, per
  `INBOX-FOUNDATION-006`; this entry's distinguishing trait is the broader
  membership-based visibility, not the auto-pick independence). `Inbox::FeatureDecisionSummary` SHALL state
  either "Ready for approval.", the held blockers' messages (prefixed
  "Held:"), or, once approved, who approved it and that it is waiting to
  merge — so the Inbox always explains what keeps a feature held and what
  clears it. `Inbox::Count`'s badge SHALL include the same scope so the
  unread-style count and the queue agree. The Inbox nav filter
  (`app/views/inbox/index.html.erb`) SHALL offer a `feature_decision` tab
  alongside the other kinds, and the empty-state copy SHALL name every lane
  kind the queue exposes (#3908).
  *Tests:* `spec/services/inbox/queue_spec.rb`,
  `spec/services/inbox/feature_decision_summary_spec.rb`,
  `spec/services/inbox/count_spec.rb`.
  *Code:* `app/services/inbox/queue.rb`,
  `app/services/inbox/feature_decision_summary.rb`,
  `app/services/inbox/count.rb`,
  `app/views/inbox/index.html.erb`,
  `app/views/dashboard/_inbox_detail_feature_decision.html.erb`.

## Create-feature and LID-planning attachment (#3863)

- [x] **DESIGN-RECONCILIATION-002** — When PR synchronization requests repository
  reconciliation, the system SHALL schedule one invocation after a fixed
  30-second window, coalesce queued requests for the same project and scope,
  serialize execution for that scope, and permit one queued follow-up for
  changes arriving during execution; repeated requests SHALL NOT extend the
  window. Each execution SHALL log process-wide resident memory before/after,
  process peak resident memory when available, allocated-object delta, elapsed
  time and completion status without content payloads, including on failure.
  Unavailable process-memory readings SHALL NOT prevent reconciliation or
  replace its original failure.
  Scheduling/coalescing SHALL occur after synchronization commits, and rolled-
  back synchronization SHALL NOT enqueue reconciliation.
  *Tests:* `spec/jobs/feature_intents/reconcile_design_artifacts_job_spec.rb`,
  `spec/services/issues/upsert_from_github_spec.rb`.
  *Code:* `FeatureIntents::ReconcileDesignArtifactsJob`, `Issues::UpsertFromGithub`.

- [x] **DESIGN-RECONCILIATION-004** — When a repository contains more than ten
  matching RDR artifacts, each reconciliation perform SHALL fetch and process
  at most ten artifact bodies, continue after the last path at the same pinned
  revision, and resolve removed-artifact findings only after the final
  complete-discovery page succeeds. If the branch revision changed during the
  page chain, the final page SHALL preserve removed-artifact findings and
  enqueue a fresh sweep.
  *Code:* `FeatureIntents::DiscoverRdrArtifacts`,
  `FeatureIntents::ReconcileDesignArtifactsJob`.
  *Test:* `spec/jobs/feature_intents/reconcile_design_artifacts_job_spec.rb`,
  `spec/services/feature_intents/discover_rdr_artifacts_spec.rb`.

- [x] **DESIGN-RECONCILIATION-001** — When a bounded repository reconciliation
  examines RDR artifacts using the project's configured `rdr_convention`
  directory and filename pattern (defaulting to `docs/rdrs/RDR-*.md`) or open design PRs at
  a pinned revision,
  the system SHALL compare declared issue-tree evidence with existing open and
  closed synchronized issues, stored identities, canonical manifests, and exact
  artifact backlinks before classifying a gap. It SHALL retain an evidence-backed
  local association with its provenance and assessed revisions when structural
  evidence is unambiguous; this resolves a finding without repairing the document.
  The system SHALL classify declared issue-tree evidence as missing, partial,
  stale/unlinked, deliberately deferred (including explicitly historical decisions),
  or unverifiable. Closed work alone SHALL NOT establish semantic implementation
  coverage. Failed or partial
  GitHub reads SHALL yield `unverifiable`, not an absence finding, and SHALL
  NOT resolve a prior open finding for the artifact. The system SHALL establish
  a configured design directory's absence only from a complete non-truncated
  repository tree, or an equivalently verified parent listing, at the same
  pinned revision; a contents-endpoint 404 alone SHALL remain unavailable
  coverage. An authoritatively absent directory, an empty directory, and a
  directory containing no matching configured files SHALL be successful empty
  discovery, regardless of LID adoption. Missing/deleted repositories,
  authentication or permission failures, transient failures, truncated
  listings, and unreadable matching artifacts SHALL remain unavailable.
  Complete successful discovery SHALL resolve stale matching-file findings and
  the directory-level unavailable sentinel when they are absent, without
  resolving unrelated paths or operator history; incomplete discovery SHALL
  not perform that cleanup. draft and
  superseded/deferred artifacts SHALL not be treated as missing merely from
  their status. Explicit GitHub issue URLs, repository-qualified shorthand,
  and declared ownership-table entries SHALL retain their repository-qualified
  identity; an external URL's `#number` label SHALL NOT become a second local
  reference, and bare shorthand SHALL remain local only in an explicit
  relationship declaration. Supported compound historical or superseded status
  forms SHALL be deferred conservatively. External work SHALL be read only
  through an authorized project coverage record; unavailable external evidence
  SHALL be unverifiable rather than missing local work. Findings SHALL retain cited evidence and last successful
  coverage, be deduplicated by artifact/revision, and SHALL NOT automatically
  create, close, transfer, or hold GitHub work. A successful RDR-directory
  discovery SHALL resolve prior open RDR findings whose artifact paths are no
  longer present; an unavailable directory read SHALL remain unverifiable and
  SHALL NOT resolve prior findings. Actionable findings SHALL appear as
  authorized Inbox traceability-gap work, including their pinned revision and
  evidence; one shared actionability rule SHALL govern the reconciliation
  result, persisted findings, and every Inbox surface (list, detail and direct
  links, badge count, filter availability, and supported API serialization).
  Informational deferred-state findings (draft, deferred, superseded, or
  historical artifacts) SHALL be retained for inspection but SHALL NOT persist
  as open action items or become Inbox work merely because those statuses were
  discovered; reconciliation SHALL record them as deferred without inventing an
  operator decision, SHALL preserve any separately recorded human decision and
  its provenance, and repeated reconciliation or revision refresh SHALL NOT
  resurrect an unchanged informational item. Missing/partial work trees and
  stale metadata SHALL stay actionable while backed by artifact evidence and a
  concrete resolution or assignment action. Inbox badge and filter caches SHALL
  invalidate when a finding enters or leaves the open state. Unverifiable
  coverage SHALL remain visible as an access/coverage problem — naming the
  known cause and recovery action, never claiming implementation or a work
  tree is missing — and SHALL NOT be hidden by a disabled project phase.
  Semantic candidate assessment SHALL use `agent_harness`
  only after structural evidence is exhausted and be cached by assessed revisions. A completed
  no-match MAY establish a missing-tree finding; unavailable, incomplete, or malformed semantic
  assessment SHALL remain `unverifiable` with its factual recovery reason and be retried by bounded
  reconciliation. Inbox, API and dashboard surfaces SHALL distinguish semantic
  assessment unavailability from incomplete GitHub access, retain the factual
  evidence, and permit revision-bound linkage to verified existing work for
  semantic unavailability without offering to file new implementation work.
  Incomplete GitHub coverage SHALL retain its access/recheck recovery path.
  Completed responses SHALL include an explicit nullable issue
  identity and a nonblank text explanation; missing, blank, or wrongly typed
  fields SHALL NOT establish missing or covered implementation work.
  Cache reuse SHALL be bound to the response-validation version. Unknown
  coverage SHALL NOT resolve an earlier finding or its operator assignment;
  verified recovery SHALL retain normal resolution behavior.
  The existing daily sweep remains the bounded fallback for unchanged inputs.
  Issue coverage SHALL load shared project records separately from issue rows,
  so project audit history is not duplicated for every synchronized issue.
  *Tests:* `spec/services/feature_intents/reconcile_design_artifacts_spec.rb`,
  `spec/services/feature_intents/persist_design_artifact_findings_spec.rb`,
  `spec/models/design_artifact_finding_spec.rb`,
  `spec/services/inbox/queue_spec.rb`,
  `spec/serializers/api/v1/inbox_entry_serializer_spec.rb`,
  `spec/views/dashboard/inbox_detail_traceability_gap_partial_spec.rb`,
  `spec/requests/inbox_spec.rb`,
  `spec/jobs/feature_intents/reconcile_design_artifacts_job_spec.rb`,
  `spec/jobs/feature_intents/design_artifact_reconciliation_sweep_job_spec.rb`.
  *Code:* `app/models/design_artifact_finding.rb`,
  `app/services/inbox/queue.rb`,
  `app/serializers/api/v1/inbox_entry_serializer.rb`,
  `app/views/dashboard/_inbox_detail_traceability_gap.html.erb`,
  `app/services/feature_intents/reconcile_design_artifacts.rb`,
  `app/services/feature_intents/persist_design_artifact_findings.rb`,
  `app/services/feature_intents/discover_rdr_artifacts.rb`,
  `app/jobs/feature_intents/reconcile_design_artifacts_job.rb`,
  `app/jobs/feature_intents/design_artifact_reconciliation_sweep_job.rb`.

- [x] **DESIGN-RECONCILIATION-005** — When an RDR's `## Metadata` section
  contains an `**Implementation prerequisite:**` or `**Implementation issue
  prerequisite:**` bullet whose text names the owning issue immediately after
  "tracked in" or "tracked by" (a GitHub issue URL, repository-qualified shorthand, or
  local bare `#number`), the system SHALL treat that reference as explicit
  implementation ownership with the same structural weight as a relationship
  keyword or ownership-table row. An issue mentioned elsewhere in the artifact
  — related work, a `Depends on`/`Blocked by` dependency, or incidental prose
  — SHALL NOT be read as this declaration and SHALL NOT alone authorize or
  establish completion of implementation work. Fenced Markdown examples SHALL NOT
  establish ownership or resolve an existing finding. A verified owning issue SHALL
  resolve an existing `missing_tree`/`partial_tree` finding for that artifact
  without requiring semantic assessment; an unauthorized or unrecognized
  owning reference SHALL remain `unverifiable` or `partial_tree` per the
  existing coverage rules, never silently resolved. Failed repository or
  issue reads SHALL continue to leave coverage `unverifiable`.
  *Tests:* `spec/jobs/feature_intents/reconcile_design_artifacts_job_spec.rb`.
  *Code:* `app/jobs/feature_intents/reconcile_design_artifacts_job.rb`.

- [x] **DESIGN-RECONCILIATION-003** — When one reconciliation sweep examines
  one or more design artifacts, the system SHALL construct and reuse one
  job-scoped, minimal issue-fact snapshot per account-authorized project for
  that sweep while exposing to each artifact only facts from that artifact's
  referenced or associated projects. Account authorization SHALL preserve each
  referenced owner/repository pair and SHALL NOT combine independently matched
  owners and repositories. It SHALL batch exact-backlink and
  canonical-manifest evidence, select only fields needed for reconciliation,
  and seed account-authorized coverage from persisted direct associations even
  when their repository is not named in the artifact body. It SHALL discard
  raw ORM issue graphs after snapshot construction. The snapshot SHALL NOT be
  reused across sweeps or revisions. A sweep with no design artifacts SHALL
  not load issue coverage; unavailable
  authorized-project coverage SHALL remain unverifiable.
  *Tests:* `spec/jobs/feature_intents/reconcile_design_artifacts_job_spec.rb`.
  *Code:* `FeatureIntents::ReconcileDesignArtifactsJob`.

- [x] **ISSUE-TREE-001** — When a feature-planning run creates or adopts
  implementation issues, the system SHALL persist an issue-tree manifest on
  its `FeatureIntent`, keyed by stable task identity and containing expected
  dependencies, repository-qualified confirmed identities, and filing
  progress. A linked issue MAY belong to multiple feature intents; title
  matching alone SHALL NOT establish membership.
  *Tests:* `spec/services/feature_intents/issue_tree_receipt_spec.rb`.
  *Code:* `app/services/feature_intents/issue_tree_receipt.rb`.

- [x] **ISSUE-TREE-002** — When feature-planning filing finishes, the system
  SHALL verify task coverage, dependency cycles, remote existence or unknown
  access state, durable local linkage, and missing native parent links before
  marking the run complete. A body-relationship reference is evidence, not a
  native-link substitute: when the plan is anchored to a `parent_issue_number`
  but GitHub has not promoted it to a native sub-issue edge, the receipt SHALL
  report the gap as unresolved and `Result#complete?` SHALL be false. Missing
  sync/link, confirmed absence, unknown API access, or a missing native parent
  link SHALL remain visible as unresolved work; opening a design PR does not
  waive this check.
  *Tests:* `spec/services/feature_intents/issue_tree_receipt_spec.rb`,
  `spec/temporal/activities/create_multiple_issues_activity_spec.rb`.
  *Code:* `app/services/feature_intents/issue_tree_receipt.rb`,
  `app/temporal/activities/create_multiple_issues_activity.rb`.

- [x] **ISSUE-TREE-003** — When a plan revision changes after verification,
  the system SHALL mark verification stale rather than reusing it. Partial
  filing SHALL retain confirmed issue identities and unresolved task
  identities for retry and operator visibility; a feature-planning run that
  fails after at least one issue has been created SHALL persist the partial
  manifest and verification on the linked `FeatureIntent` before the
  `MultiIssueCreationPartialFailure` error propagates, so the next run or
  operator retains the confirmed identities.
  *Tests:* `spec/services/feature_intents/issue_tree_receipt_spec.rb`,
  `spec/temporal/activities/create_multiple_issues_activity_spec.rb`.
  *Code:* `app/services/feature_intents/issue_tree_receipt.rb`,
  `app/temporal/activities/create_multiple_issues_activity.rb`.

- [x] **FEATURE-APPROVAL-014** — For approval-gated features, when a
  `create_feature` agent run is queued, the system SHALL create a
  `FeatureIntent` linked to that run's brief issue (`status: "discovering"`,
  `criteria_clarity_state: "pending"`), and the brief issue SHALL be linked
  back to the feature via a `FeatureIntentIssue` so the Inbox detail view
  can show the brief alongside the design PR record. The system SHALL use
  one choke point (`FeatureIntents::AttachFromAgentRun`) for both
  `create_feature` and `lid_planning` runs, so neither path can disagree
  about what a FeatureIntent records.
  *Tests:* `spec/services/feature_intents/attach_from_agent_run_spec.rb`,
  `spec/requests/projects/agent_runs_create_feature_spec.rb`.
  *Code:* `app/services/feature_intents/attach_from_agent_run.rb`,
  `app/controllers/projects/agent_runs_controller.rb`.

- [x] **FEATURE-APPROVAL-015** — For approval-gated features, when a
  `create_feature` agent run opens its docs-only RDR PR, the system SHALL
  record a `FeatureIntentDesignPr` with `design_pr_kind: "rdr"`,
  `required: true`, the PR number and head SHA read from the GitHub API
  response (not from the agent's output), and `reviewed_head_sha` set to
  the same head SHA so the staleness signal starts consistent. A chained
  `lid_planning` run SHALL record a second design PR with
  `design_pr_kind: "lid_planning"`, `required: true` for LID-mode projects
  and `required: false` otherwise. A second `AttachFromAgentRun` call on
  the same PR SHALL NOT duplicate the design PR record (uniqueness by
  `(feature_intent_id, pull_request_number)`).
  *Tests:* `spec/services/feature_intents/attach_from_agent_run_spec.rb`.
  *Code:* `app/services/feature_intents/attach_from_agent_run.rb`,
  `app/temporal/activities/create_pull_request_activity.rb`.

- [x] **FEATURE-APPROVAL-016** — For approval-gated features, every
  implementation issue filed by a `create_feature` (or chained
  `lid_planning`) run SHALL be linked to its `FeatureIntent` via a
  `FeatureIntentIssue` row at creation time (when the run records it in
  `cross_repo_issues`) so the Inbox detail view's "Proposed issue tree"
  section lists the real filed issues alongside the design PR. The link
  SHALL NOT depend on a label or auto-pick status — the
  `FeatureIntentIssue` row is the source of truth.
  *Tests:* `spec/services/feature_intents/attach_from_agent_run_spec.rb`,
  `spec/temporal/activities/create_pull_request_activity_spec.rb`.
  *Code:* `app/services/feature_intents/attach_from_agent_run.rb`,
  `app/temporal/activities/create_pull_request_activity.rb`.

- [x] **FEATURE-APPROVAL-017** — For approval-gated features, when a
  design PR (RDR or LID Planning) linked to a `FeatureIntent` is closed
  unmerged on GitHub, the system SHALL transition the feature to
  `cancelled` and SHALL close every linked issue — on GitHub and in
  Paid's database — so no runnable orphan issue remains (RDR-066
  acceptance criterion #3: "Closing the design PR unmerged leaves no
  runnable orphan issue"; closing upstream prevents the next issue sync
  from flipping a locally closed row back to runnable). The close SHALL
  be applied through `AttachFromAgentRun#detach_on_close!`, called from
  the `pull_request` webhook handler on the closed-unmerged event
  (`api/github_webhooks_controller.rb`) — the webhook is the
  reconciliation surface because GitHub emits it whether or not a Paid
  run is in flight. The cancellation lands in its own write and each
  per-issue close is best-effort, so one failing issue row cannot roll
  back the cancellation or block the remaining closes. A subsequent
  GitHub-side reopen of the same PR SHALL NOT resurrect the feature — a
  rejected design PR requires a new RDR and a new `FeatureIntent`.
  *Tests:* `spec/services/feature_intents/attach_from_agent_run_spec.rb`,
  `spec/requests/api/github_webhooks_spec.rb`.
  *Code:* `app/services/feature_intents/attach_from_agent_run.rb`,
  `app/controllers/api/github_webhooks_controller.rb`.

- [x] **FEATURE-APPROVAL-018** — For approval-gated features, evidence
  recorded on the `FeatureIntent` for design PRs and linked issues SHALL
  be grounded in the repository or the run's own output, not in human
  answers Paid invented. The `FeatureIntentDesignPr` row's
  `pull_request_number` and `head_sha` come from the GitHub API response
  on the docs-only PR opening, not from the agent summary.
  `FeatureIntentIssue` rows come from the `cross_repo_issues` the run
  recorded against the issue it actually filed on GitHub. (Decision
  recording — the `FeatureIntentDecision` grounding claim — is tracked
  separately in FEATURE-APPROVAL-019; this spec is scoped to the
  design-PR/issue-link evidence the attach service ships.)
  *Tests:* `spec/services/feature_intents/attach_from_agent_run_spec.rb`.
  *Code:* `app/services/feature_intents/attach_from_agent_run.rb`.

- [x] **FEATURE-APPROVAL-019** — For approval-gated features, when a
  `create_feature` (or chained `lid_planning`) run completes and opens its
  docs-only PR, the run path SHALL parse the run's recorded output for an
  explicitly emitted structured decisions block and SHALL record each
  emitted clarifying question and `[inferred]` decision as a
  `FeatureIntentDecision` row bound to the design claim it affects and to
  the run that emitted it. Inferred decisions SHALL carry the `[inferred]`
  flag in their prompt text so a human can confirm or reject them through
  the Inbox (FEATURE-APPROVAL-007). The parser SHALL record nothing the run
  did not explicitly emit: a run whose output contains no decisions block
  produces no rows, and malformed or incomplete items are skipped rather
  than repaired. Recording open decisions SHALL move the feature to
  `needs_decision`; a criteria-clarity evaluation that returns `clear` with
  every decision resolved SHALL move it to `ready_for_approval`
  (transitioning from `design_open`/`needs_decision` only — the clarity job
  never touches approved or terminal features). Recording is idempotent per
  run: a retried run never duplicates its own decisions.
  *Tests:* `spec/services/feature_intents/run_decision_emissions_spec.rb`,
  `spec/services/feature_intents/record_run_decisions_spec.rb`,
  `spec/services/feature_intents/evaluate_criteria_clarity_spec.rb`,
  `spec/temporal/activities/create_pull_request_activity_spec.rb`.
  *Code:* `app/services/feature_intents/run_decision_emissions.rb`,
  `app/services/feature_intents/record_run_decisions.rb`,
  `app/temporal/activities/create_pull_request_activity.rb`,
  `app/models/feature_intent.rb`.

## Immutable approval and release

- [x] **FEATURE-APPROVAL-020** — When an Inbox-authorized human approves a
  ready feature intent, the system SHALL append an immutable approval revision
  containing the actor, timestamp, source, and exact linked design-PR head
  snapshot. Re-approval after a changed head SHALL append, rather than mutate,
  the earlier revision.

- [x] **FEATURE-APPROVAL-021** — When releasing an approval-gated feature,
  the system SHALL reject the transition unless the feature is awaiting merge,
  its latest approval snapshot still equals every linked design PR head, and
  every required design PR is merged. On success it SHALL record the merged
  repository revision and transition the feature to `released`.

- [x] **FEATURE-APPROVAL-022** — When an approval or release transition is
  recorded, the system SHALL append an account activity audit event naming the
  actor when known, feature intent, transition source and target, and approval
  revision when applicable.

## Release admission (#3865)

- [x] **FEATURE-APPROVAL-023** — When an issue is linked to a feature intent
  that is not released, the system SHALL fail closed at automatic selection,
  eager seeding, dequeue, manual creation, and immediately before workflow
  dispatch. A queued run that becomes held SHALL be cancelled before it starts.
  Admission denials SHALL carry a stable machine-readable code; `revising`
  SHALL be distinct from other unreleased states, and linked-issue list
  surfaces SHALL display the corresponding derived hold without persisting it.
  When several linked features are held at once, the displayed hold SHALL
  follow a fixed precedence — approval-gated holds above confidence-driven
  holds — independent of link creation or load order, and list surfaces SHALL
  render per-issue holds from preloaded associations rather than per-issue
  link queries. A queued run cancelled because admission is denied SHALL
  persist plain-language recovery guidance derived from the denial's stable
  code: approval/release guidance for an unreleased feature and dependency
  guidance for unresolved dependencies. It SHALL NOT expose an internal RDR
  identifier.
  *Tests:* `spec/services/feature_intents/run_admission_spec.rb`,
  `spec/services/agent_runs/recheck_issue_eligibility_spec.rb`,
  `spec/services/feature_intents/issue_hold_spec.rb`,
  `spec/views/dashboard/inbox_detail_feature_decision_partial_spec.rb`.
  *Code:* `app/services/feature_intents/run_admission.rb`,
  `app/services/feature_intents/issue_hold.rb`,
  `app/services/automation/strategies/auto_pick/default_candidate_source.rb`,
  `app/services/agent_runs/recheck_issue_eligibility.rb`,
  `app/jobs/process_run_queue_job.rb`, `app/models/agent_run.rb`.

- [x] **FEATURE-APPROVAL-024** — When a feature intent is released, every
  newly admitted implementation run SHALL snapshot its `approved_design_revision`,
  and the repository checkout SHALL create its branch at that exact revision.
  Dispatch SHALL cancel a queued run if its revision no longer matches the
  feature's current released revision. The run SHALL persist that admitted
  revision as queryable provenance. Dependency edges whose endpoints are both
  linked into the feature tree SHALL be captured at attachment time, and a
  dependent SHALL receive an `in_tree_dependency_incomplete` admission denial
  until each recorded prerequisite is complete.
  *Tests:* `spec/services/feature_intents/run_admission_spec.rb`,
  `spec/models/agent_run_spec.rb`, `spec/services/containers/git_operations_spec.rb`.
  *Code:* `app/services/feature_intents/run_admission.rb`, `app/models/agent_run.rb`,
  `app/services/containers/git_operations.rb`, `app/jobs/process_run_queue_job.rb`.

- [x] **FEATURE-APPROVAL-025** — When GitHub reconciliation observes a design
  merge, a complete direct human merge with a provider-verified identity SHALL
  call `FeatureIntents::MarkApproved` before release, so the same Paid
  membership and readiness checks apply as for Inbox approval. The feature
  SHALL release only if its current human approval matches every required
  design PR head, every required design PR has merged, and the reconciler
  supplies the resulting repository revision. An incomplete merge, stale
  approval, unverifiable merger, or bot merge without prior human approval
  SHALL remain held.
  *Tests:* `spec/services/feature_intents/release_spec.rb`,
  `spec/services/feature_intents/reconcile_design_pull_request_spec.rb`,
  `spec/temporal/activities/fetch_issues_activity_spec.rb`.
  *Code:* `app/services/feature_intents/reconcile_design_pull_request.rb`,
  `app/services/feature_intents/release.rb`, `app/services/issues/upsert_from_github.rb`,
  `app/temporal/activities/fetch_issues_activity.rb`,
  `app/models/feature_intent.rb`.
