# EARS Specs: TDD Test-Review PRs (RDR-056)

> Testable claims for red-phase draft PR publication and PR-body review
> sections. Status markers: `[x]` implemented · `[ ]` active gap · `[D]`
> deferred.

- [x] **TDD-PR-001** — A `test_writing` run SHALL create or refresh the pull
  request review surface after pushing tests, and SHALL apply the
  `paid-tests-ready-for-review` label so the PR clearly waits at the red-phase
  test-review gate.
  *Code:* `app/temporal/activities/create_pull_request_activity.rb`,
  `app/temporal/activities/complete_existing_pr_run_activity.rb`.
  *Test:* `spec/temporal/activities/create_pull_request_activity_spec.rb`,
  `spec/temporal/activities/complete_existing_pr_run_activity_spec.rb`.

- [x] **TDD-PR-002** — Any PR whose diff includes tests, including Swift tests
  under a nested `Tests/` directory, SHALL include a `## Test Outline` section
  in the PR body.
  *Code:* `app/services/pull_requests/review_surface.rb`.
  *Test:* `spec/services/pull_requests/review_surface_spec.rb`.

- [x] **TDD-PR-003** — For RSpec-style test files, the test outline SHALL
  render nested suite/context titles and example titles in documentation-style
  plain text, without test bodies or assertions.
  *Code:* `app/services/pull_requests/review_surface.rb`.
  *Test:* `spec/services/pull_requests/review_surface_spec.rb`.

- [x] **TDD-PR-004** — For non-RSpec test files, the test outline SHALL render
  the nearest structural hierarchy/title summary available from the file's test
  declarations.
  *Code:* `app/services/pull_requests/review_surface.rb`.
  *Test:* `spec/services/pull_requests/review_surface_spec.rb`.

- [x] **TDD-PR-005** — For LID-enabled projects, the PR body SHALL show both
  changed LID docs/spec evidence and the existing coherence-check reporting in
  the red-phase review surface before implementation begins.
  *Code:* `app/services/pull_requests/review_surface.rb`,
  `app/temporal/activities/create_pull_request_activity.rb`.
  *Test:* `spec/temporal/activities/create_pull_request_activity_spec.rb`.

- [x] **TDD-PR-006** — In non-strict TDD mode, the scanner SHALL accept a
  `paid_agent` test-review verdict only when that review applies to the current
  test revision; older verdicts from before a newer test-writing or test-fixing
  push SHALL NOT re-apply `paid-tests-approved` or
  `paid-test-changes-requested`. The test-review run SHALL authenticate as the
  dedicated Paid reviewer and the scanner SHALL recognize that reviewer even
  when ordinary PR reviews are disabled. When no current verdict is available,
  the scanner SHALL honor the existing completed-review suppression and
  configured review-round and retry limits rather than enqueueing a review of
  identical tests indefinitely.
  *Code:* `app/temporal/activities/scan_paid_prs_activity.rb`,
  `app/controllers/api/github_proxy_controller.rb`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/requests/api/github_proxy_spec.rb`.

- [x] **TDD-PR-007** — When a current TDD test review rejects the proposed
  tests, the scanner SHALL queue a `test_writing` revision run only with a
  snapshot of the trusted review body and/or unresolved trusted review-thread
  comments that caused that rejection. The revision prompt SHALL identify the
  review provenance and require updating only the proposed tests and returning
  the PR to the test-review gate; it SHALL NOT treat implementation as complete.
  Untrusted comment bodies SHALL be excluded. If no current trusted feedback is
  available, or the latest test-writing run ended `no_changes` against the same
  feedback snapshot, the scanner SHALL escalate the PR for manual review rather
  than queueing another generic run. When that revision publishes a new commit,
  Paid SHALL replace the preceding approval or changes-requested verdict with
  `paid-tests-ready-for-review`, for both GitHub-label and local-control
  projects. A no-output run or failed/partial remote-label transition SHALL NOT
  claim a new local revision, and an older rejection SHALL NOT trigger another
  test-writing run after a newer revision exists.
  *Code:* `app/services/tdd/publish_test_revision.rb`,
  `app/temporal/activities/complete_existing_pr_run_activity.rb`,
  `app/temporal/activities/scan_paid_prs_activity.rb`,
  `app/services/automation/strategies/auto_review.rb`,
  `app/temporal/activities/queue_agent_run_activity.rb`,
  `app/services/prompts/build_for_pr.rb`.
  *Test:* `spec/services/tdd/publish_test_revision_spec.rb`,
  `spec/temporal/activities/complete_existing_pr_run_activity_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/services/automation/strategies/auto_review_spec.rb`,
  `spec/services/prompts/build_for_pr_spec.rb`.
  When `draft_review_count` has reached a positive configured
  `max_draft_review_rounds`, it SHALL escalate rather than schedule another
  automatic test-revision run, whether the verdict comes from GitHub labels or
  Paid-local control state and including repeated no-change outcomes. A current
  actionable human review thread MAY proceed through the ordinary
  human-feedback path, and an approved test verdict SHALL still transition to
  implementation; neither exception SHALL permit repeated automated rejected
  test revisions beyond the cap. A zero limit SHALL remain disabled and an
  explicit operator restart SHALL retain its established counter-reset
  semantics.

- [x] **TDD-PR-008** — A non-strict automated test-review run SHALL carry an
  immutable `test_contract` purpose and SHALL use agent_harness to assess only
  the red-phase tests and permitted intent documentation. It SHALL NOT reject
  a valid proposed contract solely because production implementation is absent,
  and unavailable local test capability SHALL be reported as a limitation
  rather than a clean verdict. Trusted current rejection feedback SHALL be
  classified through agent_harness in non-strict mode before a follow-up is
  queued, using a 300-second Numeric request timeout within a 3,300-second
  PR-scan activity that covers all ten serial PRs in a page: feedback only
  about missing implementation SHALL remain unverified and queue a bounded,
  purpose-bound test-contract review; only its clean verdict may approve the
  tests,
  capability-only feedback SHALL use bounded technical recovery and then a
  technical stop, and actual contract defects (including the defect portion of
  mixed feedback) SHALL retain their reviewer/thread provenance for test-only
  revision. An unavailable or contradictory classification SHALL stop
  technically rather than approve or replay an impossible repair. Strict-mode
  human verdicts SHALL retain their trusted feedback and test-only revision
  without automated semantic reclassification.
  Technical stops SHALL use a linked non-PR source issue as owner. Missing or
  PR-valued source links SHALL surface an actionable source-link technical
  diagnostic without inventing an owner, approving tests or queuing more work.
  *Code:* `app/models/agent_run.rb`,
  `app/services/tdd/classify_test_review_feedback.rb`,
  `app/services/automation/strategies/auto_review.rb`,
  `app/services/automation/strategy_coordinator.rb`,
  `app/temporal/activities/scan_paid_prs_activity.rb`.
  *Test:* `spec/models/agent_run_spec.rb`,
  `spec/services/tdd/classify_test_review_feedback_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **TDD-PR-009** — When an approval would start implementation, the scanner
  SHALL suppress that approval-only trigger only with evidence of completed
  implementation with a published commit after the current approval and latest
  published test revision, excluding runs returned to test review.
  Verdict currency SHALL retain known stale verdicts when recent history is
  missing and SHALL honor newer approvals observed in recent history.
  Queued approval work SHALL retain the approval/test-revision identity.
  When the PR's recent event page omits the approval, the scanner SHALL
  accept a matching label event from a bounded repository event window
  shared across the scan, subject to newer evidence in the PR event feed.
  Failed, interrupted and unverified no-change attempts SHALL remain retryable.
  New approvals, changed tests and independent actionable feedback SHALL retain
  normal scheduling. Missing or unavailable approval history SHALL remain
  permissive, including when bounded oldest/newest event windows omit it.
  *Code:* `app/services/github_client.rb`,
  `app/temporal/activities/scan_paid_prs_activity.rb`,
  `app/services/automation/strategies/auto_review.rb`,
  `app/temporal/activities/queue_agent_run_activity.rb`.
  *Test:* `spec/services/github_client_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/services/automation/strategies/auto_review_spec.rb`,
  `spec/temporal/activities/queue_agent_run_activity_spec.rb`.

- [x] **TDD-PR-010** — When a scanner observes a clean review on the current
  PR head that is bound by GitHub review identity to a completed
  `test_contract` run, it SHALL resolve only the matching-version
  `tdd_review_capability` technical blocker and SHALL audit the review/run
  evidence. It SHALL NOT resolve that blocker for a generic clean review,
  stale head, approval label, local-capability absence, or unrelated green CI.
  An existing or consumed test approval SHALL NOT bypass this reconciliation.
  A dismissed review SHALL NOT release the blocker.
  A retained `tdd_review_capability` blocker SHALL not route by itself to a
  `create_pr`/`no_changes` repair; eligible recovery remains a bounded
  `test_contract` review and otherwise the owned technical wait remains visible.
  *Code:* `app/temporal/activities/scan_paid_prs_activity.rb`,
  `app/services/pull_requests/technical_merge_blockers.rb`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`,
  `spec/services/pull_requests/technical_merge_blockers_spec.rb`.

- [x] **TDD-PR-011** — When a trusted owner approval is bound to an immutable
  red-phase revision, its revision is an ancestor of the current PR head, and
  complete comparisons prove that the approved test files and, for an
  LID-enabled project, the approved LID intent files are unchanged at the
  current PR head, the scanner
  SHALL reconcile only the matching `tdd_review_capability` blocker. It SHALL
  retain later automated coverage-only findings with review provenance and record
  the owner approval, contract identity, reconciliation, and a bounded excerpt of
  the finding bodies in the blocker audit. A classified test-contract defect SHALL
  retain the test-contract gate.
  Changed, missing, ambiguous, or incomplete authority or comparison
  evidence SHALL retain the applicable test-contract gate. Automated approvals
  SHALL continue to require a clean purpose-bound `test_contract` review; this
  exception SHALL NOT grant another implementation attempt, alter frozen tests,
  reset budgets, or bypass implementation-defect, CI, independent technical,
  hold, or merge-authority gates. After reconciling, a retained coverage-only
  finding SHALL hold the PR without queuing another implementation run. The
  comparison SHALL run only when an existing capability stop, a reported
  rejection, or a clean review makes its result actionable.
  *Code:* `app/temporal/activities/scan_paid_prs_activity.rb`.
  *Test:* `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.
