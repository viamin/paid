# Design: TDD Test-Review PRs (RDR-056)

> Design notes for the red-phase PR behavior in RDR-056: test-writing runs
> publish or refresh a draft PR whose review surface shows the proposed tests
> and, for LID projects, the updated intent docs before implementation begins.

This segment covers issue #3467 of
[RDR-056](../../rdrs/RDR-056-strict-test-driven-development-mode.md). It builds
on the project-level mode/labels in [`tdd-mode`](../tdd-mode/tdd-mode-design.md)
and the run-scoped file boundary checks in
[`tdd-write-guards`](../tdd-write-guards/tdd-write-guards-design.md).

## What this segment owns

- Draft-PR publication for `test_writing` runs: when a TDD-governed run writes
  tests, Paid either creates the PR or refreshes the existing PR body after the
  push so the red-phase output is reviewable on GitHub instead of being trapped
  in run logs.
- Automatic application of `paid-tests-ready-for-review` on `test_writing`
  runs. The label marks the PR as waiting at the red-phase gate regardless of
  whether the project uses strict or non-strict TDD; non-strict mode will later
  replace it with an automated verdict.
- Revision reset: a successful test-writing publication replaces either prior
  verdict with `paid-tests-ready-for-review`. This happens only after a commit
  was actually published. If a GitHub label operation partially fails, Paid
  leaves the local verdict unchanged and the scanner treats the older verdict
  as stale rather than scheduling another revision for it.
- Non-strict verdict freshness: a `paid_agent` approval or change request only
  counts for the current test revision. Returning a PR from
  `paid-tests-approved` back to `paid-tests-ready-for-review` invalidates older
  review verdicts so implementation cannot resume until a fresh test review
  lands on the updated tests.
- Non-strict reviewer identity and bounds: test-review runs authenticate as
  Paid's dedicated reviewer even when ordinary PR review is disabled. The
  scanner recognizes that identity independently of the ordinary-review
  enablement setting. If no current verdict is recognizable, it may request a
  review only through the existing completed-run, round, and retry limits; it
  never manufactures an unbounded pending trigger after those guards decline
  to request another review.
- Non-strict review purpose: the queued review run carries the immutable
  `test_contract` purpose. Its agent-harness review prompt evaluates only the
  red-phase tests and permitted intent docs. Missing production behavior,
  expected red assertions, and final-PR work are outside that review; an
  unavailable local test environment remains a limitation, never a clean
  verdict.
- Non-strict verdict routing: trusted feedback from an earlier or mixed-purpose
  review is classified through agent_harness before Paid chooses the next
  phase. Classification has a five-minute (300-second Numeric) total request
  budget, including runner setup and fallback attempts. A PR-scan activity
  allows 3,300 seconds: the normal five-minute scan allowance plus the
  classifier budget for each of the ten serial PRs in a page. This preserves
  time to persist every classification result or technical stop.
  Missing-implementation-only feedback cannot verify the proposed test
  contract, so Paid retains the red-phase gate and retries the purpose-bound
  review within its existing budget. Capability-only feedback follows the same
  bounded recovery, and either unverified result records a technical stop once
  its budget is exhausted. Only the contract-defect part of mixed feedback
  reaches a test-writing revision. Strict-mode human verdicts retain the trusted
  feedback and test-only phase without automated semantic reclassification.
  Owned stops use the linked non-PR source issue. If that link is missing or
  points to a PR, retain the stopped test-review phase and report the source
  link repair needed; do not fabricate ownership or dispatch another attempt.
  The review strategy must retain that stop rather than turn its diagnostic
  into a generic coding follow-up. The normal decision audit retains its
  diagnostic; the legacy dispatch list stays empty.
- Verified capability-stop recovery: when the scanner observes a clean,
  current-head review that is bound to a completed `test_contract` run, it
  resolves only the matching `tdd_review_capability` blocker version and
  records the native review/run evidence in the resolution audit. A generic
  clean review, a stale review, a label, or green CI cannot resolve that stop.
  The scanner checks for this evidence even while a test approval is visible
  or has already been consumed. A dismissed review cannot release the stop.
  A retained capability stop is a technical wait, not generic coding work: the
  scanner may request the bounded purpose-bound review while eligible, but it
  never dispatches a `create_pr` repair from that stop alone.
- Owner-approved contract recovery: a trusted owner's GitHub approval may
  authorize the exact red-phase test contract when the scanner can prove that
  the approved revision is an ancestor of the current head and, from complete
  immutable comparisons, that the approved tests and, for LID-enabled projects,
  LID intent files are unchanged. The contract identity excludes unrelated
  documentation. A later automated coverage-only finding remains
  visible with its review provenance, but cannot by itself retain the obsolete
  `tdd_review_capability` stop or rewrite the frozen contract. A classified
  test-contract defect continues through the normal rejection gate. Missing,
  ambiguous, incomplete, or changed comparison evidence retains the normal
  purpose-bound automated-review gate. This reconciliation records the owner
  approval, contract paths, retained finding provenance, and a bounded excerpt
  of the finding bodies in the blocker audit so an operator sees the later
  coverage findings; it grants neither another implementation attempt nor any
  CI, technical-blocker, hold, or merge-authority exemption. After reconciling,
  implementation still requires a clean purpose-bound review: a clean current
  review starts implementation as usual, while a retained coverage-only finding
  holds the PR (a review-strategy noop) rather than queuing another create_pr
  run. The owner-approval comparison runs only when its result can change the
  outcome — an existing capability stop, a reported rejection, or a clean
  review — and requests the largest complete file listing GitHub returns; a
  compared range beyond GitHub's 300-file comparison limit remains a known
  exclusion that retains the normal gate.
  Independently observed conflicts, failed CI, and trusted human feedback can
  still route through their existing checks.
- Draft-round cap: test-revision follow-ups caused by a persistent rejected
  test verdict are subject to the same `max_draft_review_rounds` hard cap as
  every other automatic draft follow-up, including no-change outcomes. At the
  cap Paid escalates to the operator instead of scheduling another revision.
  A current actionable human review thread may still take the normal
  human-feedback path, and a test approval may still start implementation;
  neither exception turns a persistent automated rejection into an unbounded
  test-revision route. A configured zero limit remains disabled, and an
  operator restart explicitly resets the normal draft attempt budget.
- PR-body review sections derived mechanically from the run diff:
  - `## Test Outline` for any PR whose diff touches tests.
  - `## LID Phase Report` for LID-enabled projects, summarizing changed LID
    docs/spec IDs, tests-first evidence, and the captured coherence-check line.
- Refreshing those sections on existing-PR follow-up runs so later test-writing
  passes keep the draft PR current rather than leaving stale outlines in place.
- Rejected-test revision handoff: the scanner snapshots the trusted, current
  review body and unresolved thread evidence that caused a rejection into the
  follow-up run. The prompt renders that snapshot as a dedicated test-revision
  task with the red-phase completion condition. If no trusted current evidence
  is accessible, or a `no_changes` run has already consumed that same snapshot,
  the scanner escalates the PR for manual review instead of queueing an empty
  follow-up indefinitely.

## Consuming test approval

If the PR-specific event feed omits the current approval, the scanner checks
the two newest pages of the repository event feed with the project's GitHub
credential. The scan shares that repository snapshot across PRs. It matches
the PR number and label and reconciles the transition with newer evidence
already visible in the PR's event feeds.

An approval may start implementation beyond the draft review-round cap, but
must not repeatedly start the same completed work. The scanner identifies the
approval time and latest published test revision and snapshots that identity on
its queued implementation run. A completed implementation after both boundaries
consumes the approval only with a published commit and without returning the run
to test review; active-run admission still prevents concurrent owners.
Failed, interrupted and unverified no-change attempts do not consume it.
New approvals or test revisions remain eligible, and independent feedback still
passes through the normal draft scan.

GitHub event history is bounded. The scanner reads the newest event page through
the provider's pagination link instead of searching an oldest-first prefix.
Missing, ambiguous or unavailable approval evidence remains permissive: duplicate
work is preferable to making incomplete history a new execution prerequisite.
Verdict currency uses the newest known approval across both bounded history
windows: missing recent evidence cannot erase a known stale verdict, and an old
verdict cannot override a newer observed approval.
A recorded approval snapshot must match the current approval/test revision;
late dispatch of an old decision cannot consume a new approval.
Legacy completed runs can establish consumption from their persisted phase and
timestamps when the current approval and test-revision boundaries are known.

## Test outline rendering

`PullRequests::ReviewSurface` reads the changed test files from the run's git
diff, including nested Swift `Tests/` directories, and renders a
documentation-style summary without test bodies:

- RSpec-style suites (`describe`, `context`, `feature`) become nested headings.
- RSpec examples (`it`, `example`, `specify`, `scenario`) become leaf lines.
- Non-RSpec files fall back to the nearest structural equivalent:
  `class Test...`, `test "..."`, and `def test_...` forms are rendered as suite
  and example titles so pytest/minitest-style files still produce a useful map.

The formatter is intentionally structural, not semantic: it reads known test
declaration forms from the changed files and emits plain-text outline lines in a
fenced code block. No AI call is involved.

## Existing-PR refresh

`CompleteExistingPrRunActivity` already represents "the run pushed new commits
to an open PR." This segment extends that activity to refresh the PR body's
review sections after a successful push, so a second red-phase pass that changes
tests or LID docs updates the same draft PR in place instead of relying on a
comment.
