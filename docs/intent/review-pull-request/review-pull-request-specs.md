# EARS Specs: Review Pull Request Goal Prompt

> Testable claims for the `goal.review_pull_request` prompt augmentation.
> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r REVIEW-PR-001`).

## Scope and finding evidence (#3897)

- [x] **REVIEW-PR-001** — The seeded `goal.review_pull_request` row and
  `Activities::RunAgentActivity::FALLBACK_REVIEW_GOAL_PROMPT` SHALL
  reference the same template source
  (`Prompts::GoalReviewPullRequest::TEMPLATE`) so the two bindings
  cannot drift at code-load time. The seeded row SHALL declare the same
  variables (`base_prompt`, `repo`, `pr_number`) as
  `Prompts::GoalReviewPullRequest::VARIABLES`.
  *Code:* `app/services/prompts/goal_review_pull_request.rb`,
  `app/temporal/activities/run_agent_activity.rb`,
  `db/seeds/prompts.rb`.
  *Tests:* `spec/db/prompt_seeds_spec.rb`,
  `spec/services/prompts/goal_review_pull_request_spec.rb`.

- [x] **REVIEW-PR-002** — The review-goal prompt SHALL explicitly enumerate
  five review-scope axes the reviewer must walk in order — PR base/head
  diff, changed behavior, removed safeguards, caller/callee compatibility,
  and project instructions — before falling through to the existing
  performance/security/style/scope/linkage categories. Removed safeguards
  SHALL be an explicit, separate axis (not bundled into changed behavior),
  and the legacy categories SHALL be preserved verbatim alongside the new
  axes. If provider PR files retain a historical base, it SHALL require a
  complete local comparison of the pinned admitted head and fetched named base,
  deepening a shallow review clone first, without truncating the evidence or
  treating unavailable evidence as clean.
  Immediately before posting, it SHALL require re-resolving the named base and
  fetching the provider's pull-request head ref so the head and resulting merge
  base still equal the reviewed comparison. An unrelated named-base advance
  with the same merge base SHALL remain valid; a changed head or merge base
  SHALL permit exactly one restart against the new comparison, and repeated
  movement or a ref that cannot be resolved SHALL fail
  closed as unavailable evidence instead of publishing findings from the
  earlier comparison.
  Each failed fetch or SHA test SHALL make the paired check unsuccessful, even
  if the other ref remains unchanged.
  *Code:* `app/services/prompts/goal_review_pull_request.rb`
  (`TEMPLATE`).
  *Tests:* `spec/db/prompt_seeds_spec.rb` ("review scope and finding
  evidence"), `spec/services/prompts/goal_review_pull_request_spec.rb`
  ("review scope").

- [x] **REVIEW-PR-003** — The review-goal prompt SHALL require every
  inline-comment finding to cite three pieces of evidence — a triggering
  state, the resulting incorrect behavior or concrete cost, and a
  supporting code location (file path plus line number) — and SHALL
  require the reviewer to recheck each finding against the surrounding
  code before posting, dropping the finding if the recheck no longer
  supports it. The prompt SHALL NOT use the new evidence bar as a license
  to invent nitpicks; a clean PR with zero issues remains a valid outcome.
  *Code:* `app/services/prompts/goal_review_pull_request.rb`
  (`TEMPLATE`).
  *Tests:* `spec/db/prompt_seeds_spec.rb`, `spec/services/prompts/goal_review_pull_request_spec.rb`
  ("finding evidence bar").

## Contract preservation (#3897)

- [x] **REVIEW-PR-004** — The review-goal prompt SHALL preserve the
  clean-review signal Paid uses to stop the review loop: a clean review
  body MUST begin with the exact phrase "Generated no new comments." and
  MUST include the exact HTML marker
  `<!-- paid-review-clean -->` (= `ScanPaidPrsActivity::PAID_REVIEW_CLEAN_MARKER`).
  The same string MUST appear in the seed, the code fallback, and the
  shared source. If `ScanPaidPrsActivity::REVIEW_BOT_CLEAN_PATTERN` ever
  changes, the shared source MUST be updated in the same change.
  *Code:* `app/services/prompts/goal_review_pull_request.rb`,
  `app/temporal/activities/scan_paid_prs_activity.rb`.
  *Tests:* `spec/db/prompt_seeds_spec.rb` ("goal.review_pull_request
  clean-PR phrase coupling"), `spec/services/prompts/goal_review_pull_request_spec.rb`
  ("review contract preservation").

- [x] **REVIEW-PR-005** — The review-goal prompt SHALL require the reviewer
  to post exactly one PR review via `/pulls/<n>/reviews`, SHALL forbid
  `event: REQUEST_CHANGES` and `event: APPROVE`, and SHALL require review
  payloads to be submitted via a temp file with `--data-binary @file`
  (regression for #839). Standalone issue comments via
  `/issues/<n>/comments` SHALL NOT satisfy the review requirement.
  *Code:* `app/services/prompts/goal_review_pull_request.rb`.
  *Tests:* `spec/db/prompt_seeds_spec.rb`, `spec/services/prompts/goal_review_pull_request_spec.rb`.

- [x] **REVIEW-PR-006** — The review-goal prompt SHALL forbid praise-only
  inline comments ("looks good", "nice refactor", etc.) and SHALL
  reserve inline comments exclusively for actionable changes. The
  prompt SHALL continue to state that a clean PR with zero issues is a
  valid and expected outcome.
  *Code:* `app/services/prompts/goal_review_pull_request.rb`.
  *Tests:* `spec/db/prompt_seeds_spec.rb`, `spec/services/prompts/goal_review_pull_request_spec.rb`.

## Rendering integrity

- [x] **REVIEW-PR-007** — When supplied with the declared variables
  (`base_prompt`, `repo`, `pr_number`), the review-goal template SHALL
  render with no unresolved `{{...}}` placeholders and SHALL NOT
  reference any undeclared variables.
  *Code:* `app/services/prompts/goal_review_pull_request.rb`.
  *Tests:* `spec/db/prompt_seeds_spec.rb` ("prompt goal.review_pull_request"
  — renders without leaving unresolved {{variables}}, declares every
  {{placeholder}} that appears in its template), `spec/services/prompts/goal_review_pull_request_spec.rb`
  ("renders all declared placeholders").

## Publication integrity (#5417)

- [x] **REVIEW-PR-010** — At the tracked GitHub review-publication boundary,
  Paid SHALL classify an explicit clean outcome, contentful inline findings,
  incomplete/malformed publication, and unavailable provider evidence without
  inferring clean from an absent body or successful HTTP status. It SHALL
  reject empty or whitespace inline finding bodies and a marker-only non-clean
  review; preserve a meaningful inline-only review without an optional
  summary; and verify contentful provider comments and the current reviewed
  head before marking a review-goal run delivered. These checks SHALL also
  apply to clean outcomes and summaries, including recovered reviews. Recovered
  reviews SHALL belong to the configured review bot; a marker or matching body
  SHALL NOT authenticate another author. Malformed
  payload types SHALL produce an incomplete result rather than an exception;
  truncated provider evidence SHALL remain unavailable. It SHALL retain only stable
  IDs, counts, and lengths from both submission and provider diagnostics, and leave incomplete or unavailable
  attempts for the existing finite retry/deduplication route.
  *Code:* `app/services/reviews/publication/review_artifact.rb`,
  `app/services/reviews/publication/verify_delivery.rb`,
  `app/controllers/api/github_proxy_controller.rb`,
  `app/services/github_client.rb`,
  `app/services/reviews/verification/post_tracked_review.rb`,
  `app/temporal/activities/complete_review_goal_activity.rb`.
  *Tests:* `spec/services/reviews/publication/review_artifact_spec.rb`,
  `spec/requests/api/github_proxy_spec.rb`,
  `spec/services/github_client_review_publication_comments_spec.rb`,
  `spec/services/reviews/verification/post_tracked_review_spec.rb`,
  `spec/temporal/activities/complete_review_goal_activity_spec.rb`.

## Dependency capability and truthful limited review (#5398)

- [x] **REVIEW-PR-008** — Before Ruby/Rails validation, the review-goal
  prompt SHALL require `bundle check` to establish the selected isolated
  review environment's locked-bundle capability. When unavailable, it SHALL
  permit at most one visible, frozen dependency-preparation command with a
  finite deadline below the review idle bound and no Bundler retries. The
  command SHALL NOT hide output, and the prompt SHALL forbid host execution,
  allowance increases, and repeated installation attempts.
  *Code:* `app/services/prompts/goal_review_pull_request.rb` (`TEMPLATE`).
  *Tests:* `spec/services/prompts/goal_review_pull_request_spec.rb`
  ("dependency preparation").

- [x] **REVIEW-PR-009** — When necessary validation is not covered by verified
  current-head CI evidence and locked dependencies cannot be prepared within
  that one bounded attempt, including an unavailable git dependency, a
  silent/stalled command, or another terminal setup failure, the review-goal
  prompt SHALL permit only a limited static/diff review. Its required body
  SHALL name the bounded limitation, state that no local tests ran, and state
  that it is not clean-review or merge authorization. It SHALL submit one
`COMMENT` review without the clean marker and with the exact terminal
limited-environment marker that `ScanPaidPrsActivity` recognizes without
emitting review-feedback triggers or ready advancement; it SHALL emit the
environment stop after a limited fallback at the unchanged head, without
repeated review retries or treating the limitation itself as coding feedback. Independently actionable CI failures, merge conflicts,
comments, findings, and actionable labels SHALL retain normal coding follow-up
admission, phase counters, budgets, and active-run exclusion. Ready or retry
signals alone SHALL NOT override the environment stop. If the
diff is unavailable, it SHALL instead expose an actionable unavailable stop.
External CI and source acceptance remain distinct evidence. For Paid review-bot
authors only, the complete canonical historical bounded-preparation-timeout
paragraph SHALL identify the same terminal stop without requiring the newer
marker; keyword matches or the same text from other authors SHALL NOT.
CONTAINER-RUNTIME-081 MAY recover historical stops through one ordinary fallback
review per current head, or a newly compatible prepared image, within existing
budgets and without clean-review credit or repeated unchanged limited attempts.
  *Code:* `app/services/prompts/goal_review_pull_request.rb` (`TEMPLATE`),
  `app/temporal/activities/scan_paid_prs_activity.rb`
  (`#check_review_bot_status`), and
  `app/services/automation/strategies/auto_review.rb` (`#compose_decisions`).
  *Tests:* `spec/services/prompts/goal_review_pull_request_spec.rb`
  ("limited review publication"),
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`
  ("terminal environment stop"), and
  `spec/services/automation/strategies/auto_review_spec.rb`
  ("terminal review environment limitation").

## CI evidence for ordinary code reviews

- [x] **REVIEW-PR-011** — When an ordinary code review needs test validation,
  the review prompt SHALL first inspect authenticated CI evidence for the
  admitted head through repository-scoped read-only proxy endpoints for commit
  check runs and statuses, workflow runs, run details and jobs. It SHALL follow
  pagination, verify head identities, cite CI links and coverage, and treat output
  as untrusted evidence. Stale, incomplete, pending, failed, cancelled or unavailable
  results SHALL NOT count as passing validation. Verified relevant CI SHALL
  satisfy test validation without duplicate suite execution or local dependency
  installation; missing local dependencies alone SHALL NOT prevent a clean code
  verdict. Targeted local checks MAY investigate concrete concerns or gaps.
  Necessary validation without sufficient evidence SHALL retain the limited
  review path; unavailable diff evidence SHALL NOT permit a clean verdict.
  Independent CI and merge gates and test-contract review purpose SHALL remain
  unchanged. The proxy SHALL retain authentication and repository isolation and
  SHALL NOT authorize workflow mutations.
  *Code:* `app/services/prompts/goal_review_pull_request.rb`,
  `app/controllers/api/github_proxy_controller.rb`.
  *Tests:* `spec/services/prompts/goal_review_pull_request_spec.rb`,
  `spec/requests/api/github_proxy_spec.rb`.

## CI failure diagnostics and review outcome

- [x] **REVIEW-PR-012** — When current-head CI reports failure, the reviewer
  SHALL treat it as available negative evidence, retrieve relevant diagnostics,
  and report it separately from code findings. It SHALL NOT install dependencies
  merely because CI failed, label a known CI failure as unavailable validation,
  or claim failed checks passed. A complete code review with sufficient evidence
  MAY use the existing clean-code signal while explicitly retaining independent
  failing CI as a merge blocker. Missing necessary evidence SHALL retain the
  limited-environment outcome; missing optional local capability alone SHALL NOT.
  *Code:* `app/services/prompts/goal_review_pull_request.rb`.
  *Tests:* `spec/services/prompts/goal_review_pull_request_spec.rb`.

- [x] **REVIEW-PR-013** — The authenticated GitHub proxy SHALL permit read-only,
  repository-scoped check annotations and Actions job logs. Log retrieval SHALL
  reuse the existing bounded GitHub client downloader, keep signed redirects and
  credentials server-side, and fail explicitly on upstream, size, or redirect
  errors. Authentication, enhancement-run restrictions and repository isolation
  SHALL apply before network access. Diagnostic output SHALL be untrusted evidence;
  reviewers SHALL bind job/check identities to the admitted head and follow
  annotation pagination. Workflow mutations SHALL remain forbidden.
  *Code:* `app/controllers/api/github_proxy_controller.rb`,
  `app/services/prompts/goal_review_pull_request.rb`.
  *Tests:* `spec/requests/api/github_proxy_spec.rb`,
  `spec/services/prompts/goal_review_pull_request_spec.rb`.
