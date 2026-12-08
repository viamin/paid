---
parent: PAID
prefix: REVIEW-PR
---

# Low-Level Design: Review Pull Request Goal Prompt

> Companion to the high-level design (`docs/high-level-design.md`). Defines
> the review-goal prompt augmentation (`goal.review_pull_request`) the agent
> uses to inspect a pull request and post a single GitHub PR review under the
> `paid-code-reviewer[bot]` identity.

## Purpose

The review goal is the prompt that drives every containerized agent run whose
goal is `review_pull_request`. The goal augmentation is rendered on top of a
base prompt by `Activities::RunAgentActivity#augment_prompt_for_review_goal`
(resolving the seeded `goal.review_pull_request` row, with a code-side
fallback). The augmentation must cover the same review policy in both
bindings so a missing or deactivated seed row cannot degrade the review.

This LLD scopes the prompt content itself — the reviewer scope, the
finding-evidence bar, and the contract that the agent must satisfy when
posting a review. It does **not** scope the review-loop machinery
(`ScanPaidPrsActivity`, the draft-review-round state machine, the
`paid-code-reviewer[bot]` GitHub App) — those are owned by the PR lifecycle
segments.

## Single source of truth

The augmentation template and its declared variables live in
`app/services/prompts/goal_review_pull_request.rb`
(`Prompts::GoalReviewPullRequest::TEMPLATE` and `::VARIABLES`). That module
is referenced from:

- `db/seeds/prompts.rb` — the seeded `goal.review_pull_request` row that
  is current in production prompts.
- `Activities::RunAgentActivity::FALLBACK_REVIEW_GOAL_PROMPT` — the code
  fallback used when the seeded row is missing or deactivated.

The two bindings cannot drift apart at code-load time: they reference the
same `String` object. `spec/db/prompt_seeds_spec.rb` holds a coupling spec
that asserts the seeded row's current version, the code fallback, and the
shared source all carry the same clean-review markers, request-events
prohibition, scope and finding-evidence sections, and "no nitpicks"
language. `spec/services/prompts/goal_review_pull_request_spec.rb` holds
the behavior-focused assertions on the shared source itself.

## Review scope

The review compares the admitted head with the current named base branch. GitHub
can retain a historical base and file list after accepted-main imports (#6211).
The reviewer must then fetch the named base, pin both commit SHAs, and inspect
the complete local merge-base diff. Because review clones are shallow, the
reviewer deepens the repository before computing that diff. Provider limits are
not permission to truncate that diff or claim a clean review without obtaining
it.

The paired shell check chains its fetches and tests so a later successful command
cannot conceal an earlier failure.

Both pinned refs are re-resolved immediately before posting: the named base is
re-fetched and must still resolve to the pinned base SHA, and the head must
be fetched from the provider's pull-request head ref and still resolve to the
pinned head SHA. A moved base or head restarts the review once against the new
pair, because findings from the earlier comparison can omit or misattribute
what the new base changed. Repeated movement or a ref that cannot be resolved
is unavailable evidence and fails closed: the reviewer records the unavailable
stop instead of publishing findings from the earlier comparison.

The augmentation explicitly enumerates the axes a reviewer must walk
through the diff in order. Skipping an axis is the most common way a
reviewer misses real defects or invents nitpicks:

1. **PR base/head diff.** Read the full diff (every changed file and
   hunk) and the linked issue / project review instructions before
   reading code, so you know what the PR is supposed to do.
2. **Changed behavior.** For each non-trivial change, identify the
   runtime behavior before and after. Callers and callees of changed
   symbols matter as much as the changed lines themselves — a
   "harmless" signature change is a behavior change for every caller.
3. **Removed safeguards.** Compare the new code against the old:
   deleted branches, removed validations, dropped error handling,
   loosened permissions, retired feature flags or temporary guards,
   missing authorization checks. Treat every deletion as guilty until
   proven innocent.
4. **Caller / callee compatibility.** Trace each changed public
   surface (method signature, return type, error class, route, job,
   migration, config key, JSON shape) to its callers. Flag callers
   that will break, log loudly, or silently misbehave on the new
   shape.
5. **Project instructions.** Read the linked issue, any design doc,
   and any PR-template checklist the project ships. Confirm the PR
   addresses the issue it claims to fix, follows project style and
   conventions, and stays within the agreed scope.

After walking those axes, the augmentation also covers the existing
review categories — performance, security, best practices, project code
style, scope violations, and issue linkage. Correctness and compatibility
are additive; the legacy categories are preserved.

## Finding evidence bar

Every inline comment must clear the same evidence bar. A finding without
evidence is a guess. Before posting an inline comment, the reviewer must
name:

- **Triggering state.** The input, configuration, branch, or condition
  that triggers the problem ("if `params[:foo]` is empty…", "when
  `Rails.env.test?` is true…", "on the request path with
  `Authorization: Bearer` missing…").
- **Resulting incorrect behavior or concrete cost.** Wrong output,
  exception class, security exposure, performance regression with
  numbers if available, broken caller, or user-visible regression.
  Vague "this might be wrong" framings are not findings.
- **Supporting code location.** The file path and line number of the
  triggering code, plus the file path and line number of any
  supporting context (call site, removed guard, expected behavior).
  The inline comment's `path` / `line` must point at the triggering
  code, not a downstream symptom.

The reviewer must recheck each finding against the surrounding code
(walk one or two levels above and below the cited line) before posting
and drop the finding if the recheck no longer supports it. Review
depth is not permission to invent nitpicks; every finding must clear
this bar.

## Contract preserved

The prompt and its fallback must keep the contract that ties the
agent's output to the rest of the review loop:

- **Exactly one PR review.** The reviewer must post exactly one
  review via the `/pulls/<n>/reviews` endpoint — either Case A (with
  inline actionable comments) or Case B (clean review). Standalone
  issue comments do not satisfy the review requirement.
- **Clean-review signal.** A clean review must use an empty
  `comments` array and a body that begins with the exact phrase
  `Generated no new comments.` and includes the exact HTML marker
  `<!-- paid-review-clean -->`. The phrase is matched (case-insensitive)
  by `ScanPaidPrsActivity::REVIEW_BOT_CLEAN_PATTERN`; the marker is the
  audit signal `ScanPaidPrsActivity::PAID_REVIEW_CLEAN_MARKER`. If
  either matcher changes, update the shared source together or the
  clean-review loop will silently fail to terminate.
- **Limited-environment signal.** Every limited review, including one with inline findings, must include the exact
  HTML marker `<!-- paid-review-environment-unavailable -->`. It is distinct
  from the clean-review marker and tells `ScanPaidPrsActivity` that the review
  is a terminal `review_environment_unavailable` stop, not body-only feedback
  that can start another coding or review round or advance the PR as ready.
  Independent CI failures, merge conflicts, actionable comments/findings, and
  labels retain coding follow-up admission through existing lifecycle and budget
  gates. The draft scanner still checks CI and conversation comments when the
  only blocking review signal is an environment limitation.
  An active review still excludes overlapping repair work. A ready signal or
  retry request alone cannot override the unavailable environment.
  CONTAINER-RUNTIME-081 permits one ordinary fallback attempt for historical
  stops at the current head. A limited fallback at an unchanged head remains
  stopped unless a new compatible image permits bounded recovery.
- **`event: COMMENT` only.** The reviewer must use `"event": "COMMENT"`
  and never `"event": "REQUEST_CHANGES"` or `"event": "APPROVE"`.
  Change requests are expressed through inline comments in the
  `comments` array; using `REQUEST_CHANGES` blocks PR merging and is
  automatically dismissed.
- **No nitpicks.** Inline comments are reserved exclusively for
  actionable changes. Praise-only comments and "looks good" notes are
  not findings. A clean PR with zero issues is a valid and expected
  outcome.
- **Submission via `--data-binary @file`.** Review payloads are written
  to a temp file and submitted with `--data-binary @file`. Inline
  `-d '...'` payloads break shell quoting on multiline markdown and
  apostrophes and produce malformed JSON that Rails rejects before
  the request reaches GitHub (regression for #839).

## Publication integrity

The GitHub proxy is the retained publication boundary for containerized review
runs. A successful HTTP response establishes only that GitHub accepted a
review resource; it does not establish that an actionable inline finding
survived with content. Before a review-goal run is treated as delivered, the
boundary structurally classifies the submitted artifact and the provider's
bounded evidence as one of: an explicit clean outcome, contentful findings,
an incomplete publication, or unavailable provider evidence.

A finding comment must have a non-blank body before submission. A non-clean
payload containing only Paid's marker and header is incomplete, rather than a
clean outcome. A meaningful body-only summary remains valid when it contains
no findings; a review with contentful inline comments does not require an
optional summary. For actionable submissions, the boundary verifies the
provider's comments for the created review, following that review's comment
pagination within a bounded page budget so findings recorded beyond the
first provider page are still counted, and rejects empty bodies or a count
mismatch. It also verifies that the review commit remains the current PR head
before accepting inline findings.

The boundary records only privacy-safe shape diagnostics: stable review and
comment IDs, counts, body lengths, and classification. It does not retain
raw review text, prompts, credentials, or arbitrary provider output. An
incomplete or unavailable publication is not marked as delivered, so the
existing finite review-goal retry and deduplication policy can recover it
without deleting an existing review, resetting a cap, fabricating a clean
marker, or interrupting an active owner.

Explicit APPROVE submissions remain supported without an optional summary;
the provider must actually report the approved outcome. Pending reviews are not
delivered publication.

All tracked publishers and recovered-review reconciliation consume the same
structural delivery result. A timestamp alone is not proof of content delivery.
Timeout recovery first verifies the configured review-bot author; a Paid marker
or matching body alone cannot authenticate a review.
Per-review provider comment reads use the existing review page, comment and byte
budgets; a failed page or exhausted budget is unavailable evidence, never a
complete partial result. Completed run history remains unchanged. Running legacy
receipts without verified content must pass the normal provider check before
completion; malformed delivery preserves prior reviews, timestamps and retry
history for the existing finite recovery route.

## Dependency capability and limited review

Review containers start from a locked checkout but do not imply that its
locked dependencies are available. Before a Ruby/Rails validation command,
the reviewer checks that capability with `bundle check`. A passing check is
the only local evidence that the selected review environment can run the
locked bundle; it does not attest to source acceptance or external CI.

When the check fails, one dependency-preparation attempt is permitted inside
the isolated review container. That attempt uses the locked bundle, has a
short hard deadline below the review idle deadline, has zero Bundler retries,
and leaves Bundler output visible. It must not be piped through a command
that hides progress. The reviewer does not repeat preparation, extend an
idle/retry/spend allowance, or run installation on the host. A command that
is still running is not proof of meaningful progress; only its bounded
terminal outcome can establish capability.

If the available budget cannot accommodate the attempt, if the bounded
attempt times out, or if it fails (including an unavailable git dependency),
the reviewer continues only with the existing static/diff review path. Its
one submitted GitHub review states the bounded reason, that local tests did
not run, and that the review is limited; it must not include the clean-review
marker or claim merge authorization. The review includes the terminal
limited-environment marker so the PR scanner does not treat it as ordinary
body-only feedback. If the diff itself cannot be obtained,
the reviewer records an actionable unavailable stop rather than inventing a
clean or complete review. Review bodies retain only the concise failure
category and terminal outcome, never raw dependency output or credentials.

## Recorded review environment failures

Prepared images are an optional fast path. Missing images and failed bounded
lookups select the ordinary isolated review container; they do not prevent a
reviewer from examining the diff. The existing `bundle check`, one bounded setup
attempt and truthful static-review reporting apply to that container. Building
and registration remain independent work. Disabling the fast path does not
suppress reviews and recovery never re-enables it.

Historical pre-execution failures can recover through ordinary review admission.
Historical limited reviews can receive one fallback attempt per current head;
run receipts, active-run exclusion and review budgets prevent duplicate execution
or retries of unchanged limited capability. Actual provider failures retain their
bounded retry path. A limited review reports missing local validation explicitly,
retains actionable inline findings and cannot satisfy the clean-review or merge
validation gates. External CI never becomes evidence of locally executed tests.

## Historical limited review compatibility

For Paid review-bot authors only, the exact historical bounded-preparation-timeout
notice also identifies an unavailable review environment. Match the complete
canonical paragraph, not keywords or inferred meaning. The same terminal stop
applies as for the current marker: no coding retry or clean-review credit.
Other authors and ordinary review findings retain their existing handling.
