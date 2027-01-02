# EARS Specs: Auto-Merge Strategy

> Testable claims for auto-merge policy and execution. Status markers:
> `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r AUTO-MERGE-001`).

- [x] **AUTO-MERGE-001** — When a human-authored pull request is evaluated for
  auto-merge, the system SHALL emit a merge decision only when owner approval,
  green checks, mergeability, clear review feedback, completed blocking review
  methods, fresh reviews, and resolved dependencies are all present; otherwise
  it SHALL return a noop result.
  *Code:* `app/services/automation/strategies/auto_merge.rb`.
  *Test:* `spec/services/automation/strategies/auto_merge_spec.rb`.

- [x] **AUTO-MERGE-002** — When a dependency-update bot pull request is
  evaluated for auto-merge, the system SHALL allow the bot path to skip owner
  approval and review-feedback gates, but SHALL still require bot eligibility,
  a supported merge executor author, green checks, mergeability, and resolved
  dependencies before emitting a merge decision.
  *Code:* `app/services/automation/strategies/auto_merge.rb`.
  *Test:* `spec/services/automation/strategies/auto_merge_spec.rb`.

- [x] **AUTO-MERGE-010** — When a human-authored or dependency-update pull
  request declares a qualified cross-project prerequisite, the shared
  dependency gate used by scanning and approval revalidation SHALL accept it
  only after the tracked source provider currently verifies a closed issue or
  merged pull request; its ordinary unresolved-dependency blocker SHALL direct
  an operator to the declared dependency source rather than asserting
  completion from Paid-local state.
  *Code:* `app/services/pull_requests/dependencies_resolved.rb`.
  *Test:* `spec/services/pull_requests/dependencies_resolved_spec.rb`.

- [x] **AUTO-MERGE-003** — When `DependabotAutoMergeJob` runs for a project in
  dependency auto-merge mode, the system SHALL merge only eligible Dependabot
  PRs, SHALL stop after the first successful merge in a batch, and SHALL add
  the Paid merge label/comment while treating expected merge conflicts or stale
  mergeability failures as logged non-fatal outcomes. When the GitHub App
  merge is rejected for a missing workflow permission and the project has a PAT
  push fallback configured, it SHALL retry the merge with that fallback client.
  Terminal workflow-permission merge rejections SHALL mark the synced PR row
  for the existing merge-permission cooldown and clear that marker after a
  later successful merge. When a workflow-permission rejection is terminal
  (no PAT fallback configured, or the configured fallback also failed), the
  system SHALL post exactly one sanitized, marker-deduped PR comment
  identifying the blocker and the next action, using distinct wording for the
  fallback-not-configured and fallback-failed cases, and SHALL NOT include
  raw GitHub error payloads, credential/token values, or stack traces in the
  comment body. No comment SHALL be posted for transient errors or unrelated
  non-403 failures.
  *Code:* `app/jobs/dependabot_auto_merge_job.rb`.
  *Test:* `spec/jobs/dependabot_auto_merge_job_spec.rb`.

- [x] **AUTO-MERGE-004** — When Paid evaluates an auto-merge path, the system
  SHALL persist a project-scoped, PR-scoped sanitized attempt record for merge,
  skip, blocker, and expected failure outcomes. Stored diagnostics SHALL redact
  secret material and SHALL NOT persist raw tokens, webhook secrets, raw stack
  traces, or untrusted comment bodies. Attempt rows SHALL be tenant-scoped via
  row-level security keyed on the project's account.
  *Code:* `app/services/auto_merge_attempts/record.rb`,
  `app/models/auto_merge_attempt.rb`, `app/jobs/dependabot_auto_merge_job.rb`,
  `app/jobs/auto_release_evaluation_job.rb`,
  `app/temporal/activities/merge_pull_request_activity.rb`,
  `db/migrate/20260826020009_create_auto_merge_attempts.rb`.
  *Test:* `spec/models/auto_merge_attempt_spec.rb`,
  `spec/migrations/create_auto_merge_attempts_spec.rb`,
  `spec/jobs/dependabot_auto_merge_job_spec.rb`,
  `spec/jobs/auto_release_evaluation_job_spec.rb`,
  `spec/temporal/activities/merge_pull_request_activity_spec.rb`.

- [x] **AUTO-MERGE-005** — When an open pull request is ineligible for
  auto-merge, the system SHALL persist and report the exact authoritative
  blocker signals that failed in the auto-merge evaluation, SHALL distinguish
  failed signals from later checks that were not evaluated because an earlier
  gate already failed, and SHALL format PR diagnostics from that persisted
  snapshot instead of recomputing eligibility in a second implementation.
  *Code:* `app/services/automation/strategies/auto_merge.rb`,
  `app/temporal/activities/scan_paid_prs_activity.rb`,
  `app/services/pull_requests/auto_merge_status.rb`.
  *Test:* `spec/services/automation/strategies/auto_merge_spec.rb`,
  `spec/services/pull_requests/auto_merge_status_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **AUTO-MERGE-006** — When a blocking approval exists for a human-authored
  pull request and the PR HEAD commit timestamp is newer than the latest
  blocking approval timestamp, the system SHALL mark the approval as stale
  (treating the PR as not freshly approved) only when at least one commit on
  the first-parent path from HEAD back to the approval commit introduces
  content attributable to the PR author. The first-parent path (the feature
  branch's natural history, equivalent to `git log --first-parent HEAD`) SHALL
  be classified as content-free, and the approval retained as fresh, when
  every commit on that path is a merge commit whose second-parent side is
  reachable from the PR's base branch tip AND whose tree is identical to its
  first-parent tree (no conflict resolution, no author-side change). Commits
  reachable from HEAD but NOT on the first-parent path are content-free by
  transitivity: once a merge's second parent is reachable from the base
  branch tip, every descendant of that second parent in the range is also
  reachable. Any commit that cannot be positively classified as content-free
  SHALL continue to mark the approval stale (fail closed). When the first-
  parent walk exceeds the response cap (matches GitHub's compare response
  cap of 250 commits) the range SHALL be treated as unclassifiable, the
  approval SHALL be marked stale (fail closed), and the truncation SHALL be
  logged. The classification decision SHALL be logged with the commit SHAs
  inspected so a stall is diagnosable.
  *Code:*
  `app/services/automation/signals/pull_request_collector.rb`
  (`#only_base_merge_commits_since?`, `#walk_first_parent_chain`),
  `app/temporal/activities/scan_paid_prs_activity.rb`
  (`#freshness_for_head`, `#blocking_approvals_for`,
  `#latest_approval_for`).
  *Test:*
  `spec/services/automation/signals/pull_request_collector_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **AUTO-MERGE-007** — When the persisted auto-merge blocker snapshot for
  a human-authored pull request reduces to exactly the stale-approval signal
  (every other auto-merge precondition satisfied), the system SHALL
  re-request GitHub review from the project's configured owner reviewer, at
  most once per PR HEAD commit SHA, and SHALL persist that HEAD SHA only
  after GitHub accepted the request or the request was already pending for
  that reviewer. The system SHALL NOT emit a request when any other signal
  (CI, mergeability, review feedback, blocking reviews, or threads) is also
  blocking, and a GitHub API failure while issuing the request SHALL be
  logged without failing the poll cycle or blocking other PRs in the same
  scan.
  *Code:* `app/temporal/activities/scan_paid_prs_activity.rb`
  (`#owner_approval_stale_trigger`, `#stale_approval_only_blocker?`),
  `app/services/automation/strategies/auto_review.rb`
  (`#owner_approval_stale_decision`),
  `app/temporal/activities/record_owner_review_request_activity.rb`,
  `app/temporal/workflows/git_hub_poll_workflow.rb`
  (`#record_owner_review_request`),
  `db/migrate/20260828031257_add_owner_review_requested_sha_to_issues.rb`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/services/automation/strategies/auto_review_spec.rb`,
  `spec/temporal/activities/record_owner_review_request_activity_spec.rb`,
  `spec/temporal/workflows/git_hub_poll_workflow_spec.rb`.

- [x] **AUTO-MERGE-008** — When project-level auto-merge is off, a trusted
  pull-request activation label (`paid-auto-merge`) SHALL enable auto-merge for
  that pull request only — through the Dependabot auto-merge job for
  Dependabot PRs and through the scanner's auto-merge evaluation plus
  `MergePullRequestActivity` for human/Paid PRs. `paid-in-full` alone SHALL NOT
  grant merge authority; it must be paired with the PR activation label or the
  normal project-level auto-merge setting.
  *Code:* `app/services/automation/feature_activation.rb`,
  `app/services/automation/strategies/auto_merge.rb`,
  `app/temporal/activities/scan_paid_prs_activity.rb`,
  `app/temporal/activities/merge_pull_request_activity.rb`,
  `app/temporal/activities/evaluate_dependabot_auto_merge_activity.rb`,
  `app/jobs/dependabot_auto_merge_job.rb`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/temporal/activities/merge_pull_request_activity_spec.rb`,
  `spec/temporal/activities/evaluate_dependabot_auto_merge_activity_spec.rb`,
  `spec/jobs/dependabot_auto_merge_job_spec.rb`.

- [x] **AUTO-MERGE-009** — When an agent-created or materially changed pull
  request has a specific unresolved human-only decision that ordinary
  delegated checks cannot settle — including an explicit design or intent
  approval gate, a material scope or authority change, or another decision
  automation is not authorized to make — the run-facing prompt SHALL instruct
  the agent to apply the structured `paid-hold-review` label. When effective
  policy delegates auto-merge, the prompt SHALL NOT direct a hold solely for a
  user-facing change, a request for screenshots or review, normal CI or bot
  review, missing verification evidence, or general caution; those conditions
  SHALL follow their ordinary verification or blocker path. The prompt SHALL
  scope a discretionary hold to the pull request the run creates or materially
  changes unless the assigned task explicitly requires reviewing or holding
  another pull request. When applying a hold, the prompt SHALL require a
  durable operator-visible record of the concrete unresolved decision, why
  delegated checks cannot settle it, and the PR, run, and issue evidence; the
  label, not prose, SHALL remain the merge blocker. The label SHALL block
  scan-time auto-merge eligibility and the last-mile merge activity, SHALL
  create an actionable `merge_approval` Inbox entry with a human-review
  summary, and SHALL require a human to remove it before automatic merging can
  resume, including when `auto_merge_mode` is `all`. A terminal execution stop
  on a draft pull request SHALL remain separately owned technical-recovery work
  and SHALL NOT itself create a merge decision, while an explicit
  `paid-hold-review` on that pull request SHALL remain an independent visible
  human-only decision. Existing labels SHALL NOT be automatically removed when
  policy settings change. PR prose SHALL NOT be parsed as a merge-control
  signal.
  *Code:* `app/services/automation/strategies/auto_merge.rb`,
  `app/temporal/activities/merge_pull_request_activity.rb`,
  `app/services/inbox/merge_approval.rb`,
  `app/services/prompt_assembly/sections/issue_task.rb`.
  *Test:* `spec/services/automation/strategies/auto_merge_spec.rb`,
  `spec/temporal/activities/merge_pull_request_activity_spec.rb`,
  `spec/services/inbox/queue_spec.rb`, `spec/db/prompt_seeds_spec.rb`.

- [x] **AUTO-MERGE-010** — When an automatic existing-PR run is focused on a
  merge conflict, its trusted prompt SHALL limit work to base integration and
  necessary conflict resolution within the PR's existing task and approved
  intent, and SHALL direct the agent to stop rather than broaden the PR when a
  required fix exceeds that boundary. When that run publishes its normal
  summary update, Paid SHALL assess the repair with `agent_harness` before
  accepting it and SHALL fail closed for an unavailable, malformed, or
  out-of-scope assessment. The update SHALL name the automatic rebase-conflict
  trigger, persist separate base-import and repair-authored path evidence, link
  the exact pre-run-to-result comparison, and explain that the existing
  fail-closed freshness classifier — not the repair or a re-approval alone —
  decides whether current-head review is required or automatic merging is
  possible. A matching automatic repair result SHALL make complete approved
  scope evidence mandatory for that HEAD: unavailable, malformed, rejected, or
  missing evidence SHALL remain a blocker in scan-time eligibility and the
  final merge executor recheck, irrespective of review-freshness classification,
  self-authored approval exceptions, or other auto-merge policy exceptions. An
  assessment for another HEAD SHALL not block a newer independent HEAD; a later
  complete approved assessment for the same HEAD is the bounded recovery route.
  *Code:* `app/services/prompts/build_for_pr.rb`,
  `app/services/conflict_repairs/assess_scope.rb`,
  `app/services/pull_requests/conflict_repair_scope_gate.rb`,
  `app/temporal/activities/complete_existing_pr_run_activity.rb`,
  `app/temporal/activities/scan_paid_prs_activity.rb`,
  `app/temporal/activities/merge_pull_request_activity.rb`,
  `app/jobs/dependabot_auto_merge_job.rb`.
  *Test:* `spec/services/prompts/build_for_pr_spec.rb`,
  `spec/services/conflict_repairs/assess_scope_spec.rb`,
  `spec/temporal/activities/complete_existing_pr_run_activity_spec.rb`,
  `spec/jobs/dependabot_auto_merge_job_spec.rb`.

- [x] **AUTO-MERGE-011** — When an authorized operator or agent requests a
  reassessment of an immutable failed automatic conflict-repair artifact, Paid
  SHALL run only a finite artifact-only scope assessment through `agent_harness`
  and SHALL neither rerun coding nor alter the producer run's terminal status,
  origin, or attempts. The decision SHALL be a separate record bound to the
  producer, exact pre-run SHA, integration base SHA, result SHA, and a freshly
  read current provider HEAD; a changed provider HEAD, invalid artifact,
  rejected result, unavailable provider evidence, cancellation, pause, trust,
  tenant authorization, cost admission, or concurrent duplicate request SHALL
  fail closed. The normal conflict-repair scope gate SHALL consume only a
  complete current-head decision record whose account, project, issue and
  optional requester remain bound to its producer, and preserve original
  evidence when no reassessment exists. Legacy malformed scope rows SHALL NOT
  become merge proof. A terminal timeout SHALL qualify only when the latest
  coding and push phases completed in order and a subsequent failed completion
  retains scope evidence bound to the same pre-run, base and result SHAs. Missing,
  superseded, failed or reordered phases and mismatched evidence SHALL refuse
  before provider or harness work. Reassessment SHALL preserve the timeout.
  *Code:* `app/services/conflict_repairs/reassess_scope.rb`,
  `app/models/conflict_repair_scope_evidence.rb`,
  `app/services/pull_requests/conflict_repair_scope_gate.rb`.

  Reuse and merge admission SHALL additionally bind the decision to the
  current integration base. Paid SHALL reauthorize the recorded requesting
  actor immediately before each provider or semantic operation and after
  external work before publishing evidence; a nil, removed, or
  no-longer-authorized actor cannot publish evidence. Deleting the requesting
  actor SHALL nullify its optional attribution without deleting immutable
  evidence or preventing final account-membership revocation. After semantic work it
  SHALL re-read both base and head before publishing. Unavailable and stale
  outcomes are immutable, idempotent records, while a later successful bounded
  request may supersede unavailable evidence for the same artifact range.

- [x] **AUTO-MERGE-017** — Standalone manual and automatic artifact reassessment
  SHALL bind evidence reuse, comparisons and publication to uncached current base
  and head refs. Missing refs, a head different from the immutable result, or a
  range change during assessment SHALL retain unavailable scope evidence.
  *Tests:* `spec/services/conflict_repairs/reassess_scope_spec.rb`.

- [x] **AUTO-MERGE-022** — When conflict-repair scope assessment cannot start
  because its LLM route is misconfigured, Paid SHALL retain a bounded,
  sanitized unavailable explanation that identifies the attempted assessment
  runner when available, the route eligibility decision, and whether the cause
  is unavailable credentials, an unsupported route, a policy exclusion, or
  invalid configuration. The explanation SHALL not retain credentials, prompts,
  or provider response text. The immutable repair revision and existing bounded
  artifact-only reassessment rules remain authoritative.
  *Code:* `app/services/conflict_repairs/assess_scope.rb`.
  *Test:* `spec/services/conflict_repairs/assess_scope_spec.rb`.

- [ ] **AUTO-MERGE-011** — Standalone manual and automatic artifact reassessment
  SHALL use one finite 90-second monotonic deadline, including provider metadata,
  comparisons, isolated semantic preparation/execution/cleanup, and immutable
  publication. Provider work SHALL reduce the remaining semantic allocation;
  cleanup and publication SHALL retain separate bounded reserves within the same
  deadline. Container teardown SHALL be able to use its reserve after the
  semantic deadline expires. Exhaustion SHALL never start a fallback or publish
  approval, and ordinary adapter rescues
  SHALL not swallow the enclosing deadline or cancellation. Bounded phase timing
  SHALL identify setup, comparison, semantic and publication costs without prompts,
  credentials or raw provider output. Unavailable timeout evidence SHALL retain
  the expired phase; if publication cannot complete, the terminal timeout error
  SHALL retain that phase instead. Existing authority, tenant checks, immutable
  evidence, finite retry attempts and merge stops remain authoritative.
  *Tests:* `spec/services/conflict_repairs/reassess_scope_spec.rb`,
  `spec/services/conflict_repairs/automatic_scope_recovery_spec.rb`,
  `spec/services/llm/request_spec.rb`.

- [x] **AUTO-MERGE-011** — When an automatic merge-conflict repair run
  reaches existing-PR completion, the completion activity SHALL bound the
  semantic scope assessment and its required durable bookkeeping within one
  finite enclosing activity deadline. The execute-entry PR metadata, uncached
  base/head ref reads and comparison reads that gather assessment evidence SHALL be bounded by that
  same enclosing budget, and their elapsed time SHALL be deducted before the
  assessment request is admitted; the assessment request SHALL receive
  only the enclosing budget remaining after a deliberate publication
  reserve, and a retry of that activity SHALL reuse the persisted assessment
  bound to the exact recorded pre-run, integration-base, and pushed head
  SHAs instead of re-assessing, so retries add no LLM spend. The current
  provider head SHALL match the
  producer result before reuse or assessment, and the current base ref SHALL
  supply the integration comparison. When a post-push read reports a different
  head, Paid SHALL retry the uncached ref read at most twice within the same
  deadline and use only the base paired with the matching head. When an eligible
  configured fallback is available, Paid SHALL reserve half the remaining
  semantic budget for alternatives under the existing runner policy. A malformed
  response may use that fallback, but a valid rejection SHALL end adjudication.
  Each concurrent completion SHALL keep its own refs, deadline, and phase record.
  Missing refs, a persistently moved head or failed ref
  reads SHALL produce an unavailable assessment without an LLM request. When no
  assessment budget remains after the reserve — or a bounded PR metadata or
  comparison read exhausts it — the activity SHALL record an
  unavailable assessment without issuing a request. A malformed, unavailable,
  or rejected assessment SHALL persist the exact pushed head SHA and bound
  scope status before any PR publication and SHALL remain the durable typed
  review stop (`ConflictRepairScopeRejected`) even when PR-body refresh or
  comment publication is slow, exhausted, or unavailable; ancillary
  publication SHALL run only inside the remaining reserve, SHALL be
  abandoned (with a sanitized warning) when the reserve is exhausted, and
  SHALL NOT consume the activity's remaining attempts or replace the typed
  stop with a generic timeout. The stop-path publication SHALL post at most
  one rejection comment per repair range, and the activity SHALL record
  sanitized per-component elapsed diagnostics (assessment, publication, and
  whether rejection publication was abandoned) on the run's phase record
  without persisting prompts or raw provider output.
  No new retry allowance, spend, worker slot, task-queue authority, or
  native mapping is granted by this envelope (#5310).
  *Code:* `app/services/conflict_repairs/assess_scope.rb`,
  `app/temporal/activities/complete_existing_pr_run_activity.rb`.
  *Test:* `spec/services/conflict_repairs/assess_scope_spec.rb`,
  `spec/temporal/activities/complete_existing_pr_run_activity_spec.rb`.

- [x] **AUTO-MERGE-013** — When a merge-conflict repair is scope-assessed, the
  assessment input SHALL derive its complete immutable path accounting from
  complete pre-run, integration-base, and result Git trees, while using the
  integration-base-to-result comparison only for repair-side diff text. Every
  path changed from the pre-run tree to the result tree SHALL be accounted for;
  unchanged pre-run PR paths SHALL not become candidates. A path present in the
  integration-base tree whose result tree identity (blob SHA and Git mode)
  equals that tree's entry SHALL be
  a mechanically verified base import requiring no diff text or model
  classification. A path absent from both trees SHALL remain unverified because
  tree data alone cannot distinguish a base-side deletion from a repair-side
  deletion. Every unverified path SHALL receive bounded repair-side diff
  evidence as a complete or truthfully excerpt-marked patch or an explicit
  no-patch note (binary or API-omitted). When the complete classification
  inventory or per-path evidence cannot be held within the established bounds,
  or prompt-visible path metadata contains control characters, Paid SHALL fail
  closed before the harness call rather than omit paths the response must
  classify. Mechanically verified imports SHALL remain in the final assessment
  without requiring the model to repeat them in its response; Paid SHALL
  assemble those paths into the final result while requiring semantic approval
  or rejection and model classification of every unverified path. Response path
  arrays SHALL contain only nonempty strings; malformed fields or members SHALL
  NOT be repaired by filling in verified imports or coercing values to paths.
  Output validation SHALL remain strict: every actual result path
  must be accounted for, a path outside the tree-derived base-import range SHALL NOT be
  accepted as a base import, a mechanically verified base import SHALL NOT be
  accepted as repair-authored, and malformed or path-incomplete results SHALL
  classify as unavailable. The existing >= 300-file truncation guard SHALL
  apply to the integration-base-to-result repair comparison; a truncated Git
  tree or oversized repair-side comparison SHALL fail closed, while mechanically
  verified main-branch churn SHALL not consume the classification inventory
  budget or make a small repair unavailable. No approved result SHALL be
  manufactured or a substantive rejection retried toward approval.
  *Code:* `app/services/conflict_repairs/assess_scope.rb`,
  `app/services/conflict_repairs/scope_evidence.rb`,
  `app/services/github_client.rb` (`#compare_files_payload`).
  *Test:* `spec/services/conflict_repairs/assess_scope_spec.rb`,
  `spec/services/conflict_repairs/scope_evidence_spec.rb`,
  `spec/services/github_client_spec.rb`.
- [x] **AUTO-MERGE-012** — Technical acceptance, integration, and verification
  stops SHALL be bounded internal PR state, independent of GitHub labels.
  Each entry SHALL identify its key, observed head, reason, responsible project
  issue, release condition and recorder. Confirmed project-authorized writes
  SHALL record or resolve entries with audit history; resolution SHALL name
  evidence and match the exact entry version. Unresolved or malformed state
  SHALL block scan-time and final automatic merge paths, including dependency
  updates and credential fallbacks. PR UI and tools SHALL show technical work
  and its release condition separately from human approval. Technical state
  SHALL NOT create a human-approval Inbox item, grant approval, or change labels.
  Existing human holds SHALL remain enforced until explicitly released.
  An otherwise idle authorized ready PR SHALL offer ordinary same-PR follow-up
  work for valid explicit blockers except `tdd_review_capability`, which SHALL
  remain a technical wait with only the bounded `test_contract` recovery in
  TDD-PR-010. Follow-up work SHALL carry current head, exact versions and
  release conditions. Missing/paused owners and unavailable/pending checks SHALL
  defer work. Identical started attempts SHALL NOT repeat on each poll; material
  head, entry or check changes MAY be reconsidered within existing limits.
  Queue/dequeue SHALL reject stale unstarted work and defer provider outages.
  A failed provider read SHALL defer only its follow-up, without failing the
  poll's remaining decisions. Handled provider outages SHALL log at warn
  severity; authentication failures SHALL retain error severity.
  The prompt SHALL require attributable evidence and exact-version public-tool
  resolution without manufacturing source edits. Existing policy, trust, pauses,
  review gates, budgets, deduplication and merge checks SHALL remain enforced.
  *Code:* `app/services/pull_requests/technical_merge_blockers.rb`,
  `app/temporal/activities/scan_paid_prs_activity.rb`,
  `app/temporal/activities/queue_agent_run_activity.rb`,
  `app/services/automation/strategies/auto_review.rb`,
  `app/services/agent_runs/recheck_issue_eligibility.rb`,
  `app/services/prompts/build_for_pr.rb`.
  *Test:* `spec/services/pull_requests/technical_merge_blockers_spec.rb`,
  `spec/mcp/tools/update_technical_merge_blocker_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/temporal/activities/queue_agent_run_activity_spec.rb`,
  `spec/services/automation/strategies/auto_review_spec.rb`,
  `spec/services/agent_runs/recheck_issue_eligibility_spec.rb`,
  `spec/services/prompts/build_for_pr_spec.rb`.

- [x] **AUTO-MERGE-014** — When Paid evaluates an automatic merge path, it
  SHALL inventory workflow runs for the exact pull-request HEAD
  alongside check runs. A green check-run list SHALL NOT be treated as complete
  CI when a current-head workflow run is `action_required`, failed, pending, or
  unavailable. An available empty workflow inventory SHALL preserve successful
  third-party-only check runs. An `action_required` run SHALL remain
  distinguishable as an approval wait rather than a failed test or a transient
  rerun candidate. Paid
  SHALL retain the existing head-bound trust checks for any separately
  authorized provider approval operation and SHALL NOT infer the provider
  policy cause or widen Actions trust, permissions, secrets, spending, or
  required checks.
  *Code:* `app/jobs/concerns/ci_status_verification.rb`,
  `app/services/automation/signals/pull_request_collector.rb`.
  *Test:* `spec/jobs/auto_release_evaluation_job_spec.rb`,
  `spec/services/automation/signals/pull_request_collector_spec.rb`.

- [x] **AUTO-MERGE-015** — PR scanning SHALL admit at most one automatic
  artifact-only scope reassessment per failed automatic conflict-repair producer,
  or timed-out producer satisfying AUTO-MERGE-011, when the current exact range
  has unavailable evidence or the original assessment of the unchanged result
  was unavailable on a previous base or an initial ref read failed. A missing
  base requires a matching recorded pre-run SHA and a fresh base. The latter SHALL admit only the current
  range and preserve the original assessment. Admission SHALL reserve
  one existing follow-up allowance and atomically persist its job identity and
  range. Current actor authorization, conflict-repair and continuation policy,
  trusted unpaused work, cost and PR token limits SHALL remain enforced at
  admission and execution, with authorization checked again before evidence
  publication. Reassessment SHALL use the existing harness scope assessor,
  fence both provider revisions, and have a 90-second ceiling. A completed
  assessment allowance SHALL be consumed only by a valid approved or rejected
  decision. Before each external execution, recovery SHALL durably reserve one
  attempt from a finite default budget of three attempts within fifteen minutes
  of admission. Each attempt SHALL use the lesser of the remaining execution
  window and the job ceiling. Timeout and classified transient provider or
  transport failures consume an attempt and actual cost, then use bounded
  backoff with jitter for a successor delivery. Harness and provider retry classification SHALL use error type, HTTP
  status or a typed transport cause; missing resources, other non-transient API
  failures and unclassified errors SHALL be terminal. Generic explanation text
  SHALL NOT grant retry authority.
  A fresh merge conflict SHALL take priority over reassessing the old artifact.
  If the base changes after admission or during verification with the producer
  head unchanged, Paid SHALL discard the stale range and use the existing
  attempt budget for a successor bound to the newly read base. Each attempt
  SHALL retain its base. A changed head or substantive rejection SHALL NOT
  trigger this retry. Before persisting or enqueueing any successor, recovery SHALL recheck fresh
  compatible protocol-4 consumer evidence. Lost compatibility SHALL refuse
  further automatic delivery with an actionable restoration reason, preserving
  the original job identity, deadline, consumed attempts and follow-up allowance.
  Legacy queued deliveries SHALL retain their original admission time,
  single execution allowance and consumed attempt history;
  adding budget fields SHALL NOT restart their window. Deterministic incomplete or truncated comparison evidence,
  invalid configuration or authentication failures, and valid approval or rejection
  SHALL record an actionable terminal category and SHALL NOT repeat inference.
  A queued request whose delivery failed before class instantiation with
  `ActiveJob::UnknownJobClassError` MAY be redelivered once through the existing
  job framework. Recovery SHALL retain its failed job record, consumed allowance and
  failed delivery range, recheck current authority and budgets, and bind the
  unchanged producer head to the current base. Replacement delivery identity SHALL
  prevent replay of the failed job from executing the reserved assessment.
  When the exact GoodJob delivery has finished but its request is still running,
  scanning SHALL reconcile the request to its durable range evidence or record
  a failed delivery if evidence is absent, without repeating work or charging
  another allowance. Started assessments and other
  delivery failures SHALL NOT be retried through this exception.
  Before initial reservation or replacement delivery, admission SHALL verify
  compatible GoodJob consumer advertisements refreshed within GoodJob's process
  expiry interval and an available scheduler
  for the recovery queue. Expanded retries SHALL require loaded protocol-4
  bounded-attempt, newer-base recovery and typed assessor failure support. Missing, mixed-version, stale or partial capability
  evidence SHALL enqueue no job and consume no new allowance. Advertisements
  SHALL originate from the consumer process and prove loaded timeout-artifact
  and replacement-range support; another process SHALL NOT stamp that identity.
  Repeated scans, crashes and unavailable outcomes SHALL NOT replenish the
  allowance. Approved or rejected current evidence SHALL NOT be reassessed
  automatically. Recovery SHALL preserve the producer and original assessment;
  only complete current approved evidence may release the scope gate, without
  granting review, CI or merge credit.
  Automatic reassessment SHALL use the complete-tree and integration-base-to-
  result evidence protocol of AUTO-MERGE-013, so main-branch churn alone does
  not repeat a deterministic incomplete outcome.
  *Code:* `app/services/conflict_repairs/automatic_scope_recovery.rb`,
  `app/services/llm/assessment_fallback.rb`,
  `app/services/conflict_repairs/assess_scope.rb`,
  `app/jobs/reassess_automatic_conflict_scope_job.rb`,
  `app/services/conflict_repairs/scope_recovery_consumers.rb`,
  `config/initializers/scope_recovery_consumer.rb`.
  *Tests:* `spec/services/conflict_repairs/automatic_scope_recovery_spec.rb`,
  `spec/services/conflict_repairs/assess_scope_spec.rb`,
  `spec/models/good_job/process_scope_consumer_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **AUTO-MERGE-016** — When the repository administrator has explicitly
  disabled a known optional screenshot workflow in `viamin/paid`, Paid MAY exclude
  only its
  pre-execution `startup_failure` from applicable workflow inventory after a
  fresh provider read proves matching positive workflow identity, exact path
  and `disabled_manually` state for the observed HEAD. Active, unknown,
  unavailable, mismatched and incomplete observations SHALL remain blocking.
  Canonical run paths SHALL ignore GitHub ref suffixes. Metadata lookup
  permission and transport errors SHALL retain the run and other workflow
  evidence without recording a shared GitHub health failure. Global credential
  refresh and rate-limit handling SHALL remain unchanged.
  Actual check failures and all CI, system and security workflow failures SHALL
  remain unchanged. Historical provider records SHALL NOT be deleted or
  rewritten, and Actions event policy SHALL NOT be broadened.
  *Code:* `app/services/github_client.rb`.
  *Tests:* `spec/services/github_client_spec.rb`.

- [x] **AUTO-MERGE-018** — When PR scanning authorizes a transient GitHub
  Actions CI retry, it SHALL request one complete workflow rerun per distinct
  failed workflow run ID so sibling plans, reports and aggregation belong to
  the new attempt. Existing transient classification, cooldowns, authorization,
  budgets and required checks SHALL remain enforced. The retry SHALL NOT treat
  a failed-jobs-only rerun as a complete attempt or weaken receipt identity
  checks. When no provider rerun request succeeds, the existing CI-failure
  trigger SHALL remain and no successful-request cooldown SHALL be recorded.
  *Code:* `app/temporal/activities/scan_paid_prs_activity.rb`.
  *Tests:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **AUTO-MERGE-019** — When the workflow records an automatic ready-phase
  coding follow-up, Paid SHALL require admission or a retry of the same
  admission before consuming the follow-up allowance or removing actionable
  labels. Refusals and cross-goal duplicates SHALL preserve both.
  *Code:* `app/services/automation/workflow_decision_executor.rb`.
  *Test:* `spec/services/automation/workflow_decision_executor_spec.rb`.

- [x] **AUTO-MERGE-020** — When an automatic Actions rerun is requested, Paid
  SHALL suppress stale failure triggers for the exact head and requested
  workflow attempts while those attempts are pending or within the bounded
  observation window. It SHALL allow new terminal failures and unrelated
  failures to trigger repair and SHALL NOT rerun the same tracked identity
  repeatedly on the unchanged head.
  *Code:* `app/services/ci/retry_receipt.rb`.
  *Test:* `spec/services/ci/retry_receipt_spec.rb`.

- [x] **AUTO-MERGE-021** — When two consecutive automatic coding follow-ups for
  the same PR revision and focus terminate with the same classified
  validation or infrastructure failure, Paid SHALL park that focused work
  until its revision changes, a manual attempt succeeds, or an explicit
  operational reset supersedes the failures.
  *Code:* `app/services/pull_requests/repeated_repair_failure.rb`.
  *Test:* `spec/services/pull_requests/repeated_repair_failure_spec.rb`.

- [x] **AUTO-MERGE-024** — When an authorized project owner explicitly approves
  and delegates delivery of one design revision, Paid SHALL bind the repository,
  PR head, target design issue, issue-intent revision and reviewed criteria,
  SHALL permit only that delivery with project auto-merge off, and SHALL retain
  explicit holds and revocation. Before merge, Paid SHALL revalidate current
  authority and all normal merge signals and submit the approved expected head;
  a changed head or intent SHALL require a new authorization. Paid SHALL NOT
  fabricate a GitHub review or waive repository protection.

- [x] **AUTO-MERGE-023** — When authorized design delivery is retried, Paid SHALL
  observe an already merged PR before attempting another merge, retain the
  delivered immutable revision, and resume only the explicitly authorized target
  through report-only acceptance and guarded closure. A bounded periodic sweep
  SHALL recover lost job or webhook delivery without changing project defaults.

- [x] **AUTO-MERGE-025** — When two consecutive automatic CI repairs produce
  no Git changes on the same PR head and equivalent failed-check evidence,
  Paid SHALL stop automatic CI repair admission and expose the head, failed
  checks, attempt IDs and actionable recovery through existing technical
  blockers and delivery telemetry. An unlinked PR SHALL remain parked and
  identify its missing source link. Reviews SHALL neither consume nor renew
  the bound. Polling,
  duplicate delivery and changed provider check/run IDs alone SHALL NOT renew
  it. Missing output SHALL preserve an exhausted allowance for the same
  failed checks. Independent review feedback SHALL remain actionable while
  CI repair is parked. New commits, different failure content, successful manual repair and
  explicit operational reset SHALL permit re-evaluation without declaring CI
  successful or bypassing other merge gates.
  *Code:* `app/services/pull_requests/repeated_repair_failure.rb`.
  *Tests:* `spec/services/pull_requests/repeated_repair_failure_spec.rb`,
  `spec/temporal/activities/queue_agent_run_activity_spec.rb`.

- [x] **AUTO-MERGE-026** — A CI setup repair SHALL remain bound to its observed
  PR head and failed-check identity. Admission SHALL reuse the existing repair
  owner or run and SHALL refuse pending, stale, unavailable-authority, active,
  or exhausted work. A repair that changes source code must be followed by the
  actual required check passing on the resulting head before merge; an
  environment diagnosis preserves its technical blocker and identifies the
  owner and resume evidence. Missing diagnostics SHALL NOT establish a source
  defect, and no repair may remove required checks or weaken coverage. The
  repair prompt SHALL name the `ci_environment_unavailable` technical merge
  blocker key so an environment diagnosis is recorded instead of retried.
  *Code:* `ScanPaidPrsActivity#ci_failure_triggers`,
  `Activities::QueueAgentRunActivity`, `PullRequests::RepeatedRepairFailure`,
  `Prompts::BuildForPr#ci_repair_packet`, `Automation::Strategies::AutoMerge`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/temporal/activities/queue_agent_run_activity_spec.rb`,
  `spec/services/pull_requests/repeated_repair_failure_spec.rb`,
  `spec/services/prompts/build_for_pr_spec.rb`,
  `spec/services/automation/strategies/auto_merge_spec.rb`.
