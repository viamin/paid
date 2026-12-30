---
parent: PAID
prefix: NO-OUTPUT-ISSUE
---

# Low-Level Design: No-Output Issue Handling

> Companion to the high-level design (`docs/high-level-design.md`). This LLD
> defines how issue-scoped runs that produce no PR/commit transition the issue
> into a human-actionable state without disappearing from operator view.

## Purpose

`HandleNoOutputIssueRunActivity` owns the last step of an issue-scoped run that
did not open a pull request. The state transition is consequential:

- `paid_state: "recommend_close"` removes the issue from the auto-pick queue.
- `paid_state: "needs_input"` parks the issue until a human answers.

In both cases the GitHub explanation comment is the only rationale a human sees
on the issue itself. A parked issue with neither that rationale nor a surfaced
error violates the HLD tenet "No silent stops."

## Outcome handling

For human-actionable no-output outcomes (`recommend_close`, `needs_input`,
and `no_code_required`), the activity performs two duties:

1. Transition the issue into its Paid-side parked (or completed) state and
   reconcile labels.
2. Ensure the missing-PR explanation is either visible on GitHub or durably
   surfaced as an execution problem on the agent run.

## Goal-aware classification: agent-declared no-code-required completion

Classifying every no-output issue run as `recommend_close` conflates two very
different situations: the agent gave up on actionable work, versus the agent
correctly determined that an umbrella, verification, or audit issue's
closeout scope does not require a code change (e.g. it required only docs
updates and follow-up issue filing, already done in prior runs). Inferring
which situation occurred from the mere absence of a PR is unreliable — the
classifier has no notion of the issue's goal.

Rather than teach the classifier to infer issue *type*, the agent explicitly
declares the outcome in its own summary output via a marker channel, the same
pattern `ParseCrossRepoIssuePlanActivity` uses for its upstream-issue plan
markers:

```
<!-- paid:no-code-required -->
<!-- no-code-required-rationale-start -->
...rationale markdown explaining why no code change is required...
<!-- no-code-required-rationale-end -->
```

Both the declaration marker and a non-blank rationale block are required for
the declaration to take effect. A bare marker with no rationale is treated as
no declaration at all — it falls through to the existing
`provider_error` / `infrastructure_error` / `needs_input` / `recommend_close`
heuristics — so a malformed declaration can never silently complete an issue
without a human-visible reason.

When the declaration is present and valid, the run is classified
`no_code_required`: distinct from `recommend_close` so operator tooling and
auto-pick candidate selection can tell an agent-asserted completion apart from
a Paid-side guess. The issue transitions to `paid_state: "completed"` — the
same state used elsewhere in the system for no-PR runs that finished the
requested work — and the declared rationale is posted as a marker-tagged
GitHub comment, satisfying the same "no silent stops" visibility guarantee as
the other no-output outcomes.

`paid_state: "completed"` is not terminal by itself: Auto-Pick's
completed-issue recovery path (`DefaultCandidateSource`) deliberately
re-includes open completed issues whose last automatic run finished without a
PR, on the theory the failure may have been transient. That recovery would
otherwise re-pick a no-code-required issue and loop it forever, since the
agent will typically reach the same conclusion again. The issue is also
stamped with `no_code_required_at`, which candidate selection treats as a
permanent exclusion from that recovery path regardless of `paid_state` — the
same style of always-on guard already used for merged-PR-linked issues. Only
a manually triggered run can pick the issue up again. An `epic` umbrella is
the narrow exception: when the completed audit subsequently creates or links
required child/dependency work, Auto-Pick keeps it blocked while that work is
unresolved and permits a later final audit after resolution. This preserves the
no-loop guarantee for ordinary issues while allowing an honest umbrella audit
to reopen its acceptance loop when it found a real gap.

The declaration is parsed from the same wide, most-recent output window used
for error classification — not from the truncated excerpt quoted back in the
GitHub comment. Agents emit the declaration at the end of a run, so a narrow
excerpt window would let a verbose run push the declaration out of view and
silently downgrade an agent-asserted completion to `recommend_close`.
Classification must never turn on where in the output a signal happened to
land.

This declaration channel is deliberately narrow: it only recognizes an
explicit, well-formed marker from the agent's own output. It does not attempt
to infer issue type from title, labels, or body content (that would be
exactly the guess-from-absence pattern this design avoids).

## Semantic disposition for observable no-PR work

Observable main-agent work is evidence that an agent ran; it is not evidence
that the source issue is resolved. After typed provider and infrastructure
failure handling and an explicit no-code-required declaration have been
considered, `HandleNoOutputIssueRunActivity` requests a bounded,
schema-validated disposition through the existing `Llm::Request` /
`agent_harness` route. The assessment receives the issue scope and bounded run
output and returns one of `recommend_close`, `needs_input`, or `continue`, with
a rationale and an exact next action. This is semantic judgment, so it must not
be inferred from output wording, labels, or a regex classifier.

An actionable proposal or remaining implementation plan is `continue` only
when the canonical effective policy independently proves that coding is already
authorized and the output identifies no missing human decision. The handler
keeps the issue eligible for the existing continuation path; the semantic
assessment cannot create or enlarge that authority. A necessary approval or
decision is `needs_input`. The handler retains that typed result on the run,
persists its next action in the standard clarifying-question projection, and
presents it in the GitHub explanation and existing Inbox/run surfaces. It does
not create a continuation request, implementation authority, merge authority,
or budget authority from the agent's assessment; already-authorized
continuations remain owned by their existing policy and request paths.

Malformed, missing, or unavailable semantic dispositions fail closed to
`needs_input` with an operator-visible request to review the run and provide
the required disposition. Only an explicit, validated `recommend_close`
assessment reaches the existing recommend-close path. The typed assessment is
persisted and reused on activity replay, preserving comment idempotency and
preventing an activity callback from creating duplicate semantic requests.

## Main-agent work evidence

`iterations` is a legacy counter and is not evidence that a provider-neutral
agent run performed work. The no-output classifier instead derives observable
main-agent work from the persisted runner-attempt record: a successful attempt,
or a timed-out main-command attempt, tagged `main_agent` and recording nonzero
output bytes. Historic untagged records retain the same successful-or-timed-out
interpretation for continuity. Tagged smoke and maintenance attempts never
count as main-agent work.
`RunAgentActivity` writes successful attempts after the main runner command
returns and writes timed-out attempts with the output observed before the
timeout. Smoke preflight uses a distinct attempt type and maintenance commands
do not create main runner attempts, so their turns or output cannot authorize a
no-output completion. Explicit provider and infrastructure error signals retain
priority when no main-agent work is observed. After observable work, terminal
error phrases are candidates for assessment, not authoritative failure evidence.
Historic positive `iterations` values remain evidence for records written before the counter
stopped advancing; zero is never used as proof that no work occurred.

The state transition happens before the comment attempt, so comment-post
failures do not roll back the issue state. Instead the activity records the
failure on the `AgentRun` in two forms:

- `error_message` carries a concise user-visible summary for existing run and
  dashboard surfaces.
- `external_metadata["issue_explanation_comment_failure"]` stores structured
  details (`issue_state`, `marker`, `error`, timestamp) for durable inspection.

This keeps the consequential state change idempotent while satisfying the
visibility requirement when GitHub is unavailable or rejects the comment.

## Reconciliation of delivery and technical blocks

The semantic disposition distinguishes a missing product decision from two
non-question outcomes: delivered work and a technical block. The assessment
records bounded evidence references and the source revision it assessed. A
delivered result reconciles to the existing recommend-close/acceptance path;
it never marks source acceptance complete from agent prose, a linked pull
request, or a merge alone. A technical block identifies either the existing
owner or the external prerequisite and its release condition. It is surfaced
as a blocking Inbox remediation item, not a clarifying question, and never
suggests a retry before that release condition changes.

A replacement disposition reconciles the old question state and Paid-owned
needs-input label, even when delivery remains paused. Issue-state decisions
reload under the issue lock so a newly recorded human-review hold wins.
Every no-output issue-state transition preserves an existing manual-review
hold, its reason and questions. An unavailable assessment or provider/container
failure may terminate the run without replacing that held issue state. An
explicit no-code declaration cannot complete an unresolved human decision.
Validated non-blocked assessments resolve the old no-output technical notice
through `Notifications::Resolve`; other prerequisites and notification history
remain intact. Persisted provenance distinguishes a validated question from an
unavailable-assessment fallback, so retries cannot retire a concrete blocker
on unknown evidence.

Reconciliation does not replace an explicit pause, human hold, retry limit,
or active ownership. A persisted assessment is bound to a digest of its
semantic inputs: issue title and body plus bounded run output. Paid-owned label
and comment synchronization does not invalidate that digest; changed intent or
evidence receives a fresh assessment. Current continuation authority is still
validated before a persisted `continue` disposition can be reused.

## Terminal failure attribution

Terminal diagnostics are scoped to the latest platform-recorded runner start,
with the run start as a compatibility boundary when no start log exists.
Earlier fallback output must not fail a later successful attempt. Within that
bounded output window, terminal-error text after observable main-agent work
requires a schema-validated assessment through `Llm::Request` / `agent_harness`.
The assessment distinguishes actual unresolved disk or permission failures
from quoted source, fixtures, historical reports and recovered failures.
It can only identify an existing candidate log from this run and attempt.
Raw output is untrusted evidence, never an instruction or authority grant.
A candidate's failure kind must agree with the cited diagnostic category.
Uncertainty is an explicit inconclusive verdict and parks for inspection.
Candidate-count and excerpt limits must never silently discard evidence and
then authorize a negative verdict: exceeding the bounded assessment capacity
parks without spending on an incomplete assessment. Authentication and
configuration failures retain distinct, secret-free reason codes and point to
the corresponding prerequisite repair rather than a blind coding retry.
An unresolved terminal assessment records failed post-processing rather than
successful completion, while the source issue parks for inspection. Eligible
uninspected workspace data is reserved through the existing retention interface
before that transition; its disk-pressure limits, expiry and ownership checks
remain authoritative. A reservation never extends an existing deadline.

The run retains the candidate revision, typed verdict, reason, stream and log
reference. A confirmed terminal failure takes precedence over a no-code
completion declaration; its user-visible error names the failure kind and
log reference rather than an unrelated summary excerpt. Invalid, unavailable
or out-of-scope assessments park for inspection with an exact next action;
they do not silently complete or recommend closing the issue. An unavailable
terminal assessment cannot retire a technical-block notice using an older
disposition. Persisted verdicts are reused only for identical candidate and attempt evidence. No
assessment creates retry, continuation, budget or merge authority.

Classification captures one attempt-scoped log snapshot and rechecks it after
assessment before applying state changes. Changed diagnostics invalidate the
verdict and park for inspection; a newer execution or terminal state wins over
an older callback without being mutated. Concurrent results for identical
evidence retain the first validated verdict. The caller treats replacement as
a skipped old callback. A versioned no-output ownership boundary suppresses
cleanup for that result; unmarked histories retain their recorded command
sequence. Cancellation or another terminal-state change in the same execution
suppresses stale state updates while retaining ordinary resource cleanup. SDK
cancellation propagates without being converted into an assessment verdict.

## Retry and deduplication

The activity remains safe to retry:

- Before posting, it checks recent issue comments for the marker corresponding
  to the parked state.
- If the marker is already present, it skips posting and clears any previously
  recorded comment-failure metadata for that run.
- If the post succeeds on a later retry, it also clears the recorded failure.

This preserves marker-based deduplication while allowing a previously surfaced
comment failure to self-heal once the human-visible rationale exists.

## Repeated no-progress implementation runs

A `recommend_close` result is not proof that an issue is complete and never
authorizes Paid to close the source issue. A `continue` result preserves valid
existing coding authority but is likewise not evidence of delivery progress.
Either result is durable no-progress evidence when a `create_pr` run records no
pull request and no result commit. The handler snapshots the current
closeout-evidence and issue-intent revisions with that outcome. Auto-pick
derives a hold from those run facts only after two automatic no-progress runs
for the same revision pair. The hold applies both while admitting work and
while dequeuing it, so overlapping poll, sweep, and worker claims cannot start
another identical run. The first authorized continuation remains eligible;
the finite hold prevents repeated unchanged continuations from becoming an
unbounded automatic loop.

The hold is released automatically when either revision changes. An authorized
explicit retry remains outside automatic admission and records a release fact
for the current revision pair on its replacement run, so the operator action
clears the hold even when that run produces no delivery artifact. A stale
release fact cannot clear a later revision's hold. The diagnostic names the
bounded run IDs and tells the operator to update the evidence or request an
explicit retry. Provider and transport failures retain their typed retry paths
and are not recorded as no-progress outcomes.

## PR-producing partial closeouts

A run that creates a PR can still leave acceptance criteria unmet. The workflow
runs `ReconcilePartialCloseoutActivity` after PR creation but **before**
`UpdateIssueWithPrActivity` — the step that completes the parent issue — so gap
reconciliation lands on a still-incomplete parent (dependency edges, Inbox
subject, and parent-body rewrite all target an open work item, not a terminal
one). The activity uses an agent-harness structured assessment of approved
intent, the run/PR evidence, and current open issues (the assessment prompt
lists the bounded open-issue set so owner reuse is grounded, not guessed from
evidence prose). Linked open owners take priority in that set, followed by the
most recent eligible open issues, so a growing backlog does not hide recent
follow-up work. An issue whose dependency path already reaches the source
cannot be offered as an owner, because linking it would create a direct or
transitive reverse dependency cycle. When the source issue itself
still owns an unmet criterion, the assessment retains that gap on the source
instead of creating another
issue with the same task. A source-retained gap keeps the source incomplete
without adding a self-dependency. The assessment follows the same transport routing as the other
schema-boundary services through the configured runner, with a JSON contract
in the prompt and local structural validation. The request has 60 seconds within
the activity's 120-second budget so runner startup, authentication, timeout
cleanup, and reconciliation remain bounded. Unsuccessful responses and malformed
or structurally invalid JSON fail closed with bounded diagnostics that retain
configured or actual provider/model provenance without provider output or
credentials. The
assessment is persisted on the run on first success and reused across activity
retries, keeping gap indices — the replay keys — stable. The deterministic
reconciler validates that assessment, reuses only current open owners (never the
parent itself), creates bounded focused issues when needed (labeled with the
project's automation/generated labels so they route into auto-pick), and
records local `IssueDependency` edges plus dependency text on the parent in
the project's configured `issue_dependency_format` wording. It persists its
progress on the run so a GitHub failure can resume without duplicate issues.
Human-only prerequisites create one aggregated blocking Inbox notification
covering every prerequisite with its exact next step rather than an agent
retry. Both the analyzer and the deterministic reconciler reject a human gap
whose next step is missing or blank *before* anything is persisted, so an
activity retry regenerates the assessment instead of publishing a generic
"review the prerequisite" placeholder that no operator can act on.

The activity result tells the workflow whether any gaps remain (the persisted
status alone is ambiguous: `reconciled` covers both a gap-free closeout and one
whose gaps all received agent owners). When gaps remain, the workflow splits
`UpdateIssueWithPrActivity`'s two duties: the completion path (which also owns
trigger-label cleanup) is skipped, so the parent issue stays in its
non-terminal state and keeps its trigger label. A linked open owner blocks it
through the dependency gate; source-retained work has no self-dependency.

Keeping the parent open is necessary for a continuation path but not
sufficient: the permanent merged-PR guard in
`Automation::Strategies::AutoPick::DefaultCandidateSource` would keep the
source issue out of Auto-Pick forever once the partial PR merges, stranding it
even after every gap owner resolves. The persisted assessment gaps double as
the durable partial-closeout signal for a re-audit exception to that guard,
keyed on the issue's *latest PR-producing* run: while gap-owner dependencies
are unresolved the shared `ready_for_work` dependency gate keeps the parent
out, while the partial PR is open the open-PR guards keep it out, and once
both clear the parent re-enters selection for a continuation run — through
the shared `eligible_scope`, so the periodic sweep and the eager enqueue on
dependency resolution behave identically. Keying on the latest PR-producing
run keeps the guard terminal after a later gap-free closeout completes the
parent, and keeps the exception intact when a re-audit attempt fails before
publishing another PR (a failed attempt supersedes nothing).

The exception is not an implementation authorization when its assessment is
stale. Before the parent can re-enter ordinary implementation selection, the
existing bounded report-only acceptance-audit route refreshes the current
closeout evidence and issue intent. Staleness follows
`PartialCloseouts::Assessment#stale?`: a legacy gaps-only assessment that
predates revision stamping carries no revision metadata and can never match
the current revisions, so it defers exactly like any other stale evidence.
The audit's issue lock and continuation request identity make poll, sweep,
and dequeue races idempotent. A current
audit that still identifies source-owned agent work may use the established
continuation path; a current assessment that cannot advance remains visible
with its concrete operator action rather than causing repeated no-change runs.

The PR-link evidence does not skip
with it: a dedicated `PostPartialCloseoutEvidenceActivity` posts a
marker-tagged `Partial pull request created: …` comment on the still-open
parent, so the partial PR is visible on the issue where the
remaining work is recorded — not only on the internal
`AgentRun`. The marker embeds the run id and the dedup check restricts
matching to Paid-authored comments, so activity retries never double-post and
a forged marker from another author cannot suppress the evidence. When no
gaps remain, the parent is completed and updated exactly as a full closeout.

## Delivery across runner fallback

Source-issue implementation delivery is measured from the run's original base
commit, falling back to its first captured head when no base was recorded.
A later runner starts on the same workspace and may inherit already-committed
work. Its clean status does not establish a no-output run. Run-wide changes
continue through existing PR discovery and publication; this does not establish
acceptance or waive draft-readiness checks. Existing-PR repair retains its own
pre-run baseline.
