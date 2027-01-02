# LLD: Partial-Closeout Recovery

```yaml
parent: operator-inbox
prefix: PARTIAL-CLOSEOUT
```

## Problem

Auto-pick eligibility guards are deliberately `paid_state`-independent: once a
merged PR row is authoritatively linked back to a source issue
(`EAGER-QUEUE-011`) or an agent declares a no-code-required completion
(`AUTO-PICK-QUEUE-004`), the issue stays out of selection forever regardless of
internal state. That is the correct duplicate-work default, but an issue whose
merged PR intentionally did not close it (no closing reference) and whose
follow-up work could not be filed or completed disappears from every
actionable surface: it is in no Inbox lane, no lifecycle bucket, and re-setting
`paid_state` does not lift the guard. Operators currently need
database-level investigation to distinguish completed work from a stranded
partial closeout (#4120; examples #3860, #3861, #3871, #3930, #4013).

## Scope

Companion workstreams, not prerequisites: #4118 (automatic continuation after
merged partial PRs) and #4119 (gap ownership / follow-up filing). This segment
delivers visibility + authorized recovery on its own.

Hosted CI observations use the
[hosted verification contract](../hosted-ci-verification/hosted-ci-verification-design.md).
That child segment owns provider identity, complete artifact coverage and
projection into semantic audits. Hosted checks retain the source issue's full
criterion inventory and do not establish runtime adoption or close an issue.

## Design

Historical prerequisite merge reconciliation (`GITHUB-SYNC-022`) refreshes the
dependent project projection. The normal automatic audit sweep re-evaluates
prerequisites with its existing owner, deduplication and attempt limits. Merge
metadata alone neither satisfies source criteria nor records deployment.

### Mixed human and technical prerequisites

An authorization to use a representative environment, credentials, or scope is
human evidence, not a property inferred from a successful command. An assessor
therefore records it as an attributed human gap with a stable authorization
identity and records the resulting measurement or check as a distinct technical
criterion carrying that identity. The human prerequisite is retained in the
human Inbox and becomes effective only after submitted evidence is independently
validated. The technical criterion remains in the existing reviewed-recipe
`TechnicalPrerequisites` path; it refuses execution until the paired
authorization is current. Independent blinded or other human judgments do not
carry an authorization identity and cannot be satisfied by technical evidence.

Technical validation records its pinned checkout, reviewed recipe, selected
environment/image/tool identity, criterion, result, and cleanup provenance.
Before claiming native execution, prerequisite validations share the ordinary
scheduler advisory lock and capacity admission with merged-revision closeout
verification. Admission reserves the selected host through the existing running
AgentRun before provisioning. A busy scheduler or capacity denial leaves the
same run queued with an inspectable reason; a bounded periodic sweep redelivers
queued validations without creating a new attempt. Every claim rechecks human
authorization and existing performance-pause policy. Execution remains pinned
to the admitted host and fails closed if that host becomes incompatible.
Capacity recovery preserves this same native identity. The ordinary active-run
issue and PR indexes intentionally exclude `closeout_verification`; therefore
stale recovery compares a native closeout sibling only by its reviewed mapping,
criterion, source/target, recipe version and digest, and generation. A distinct
criterion for the same issue or PR is not a successor. A same-identity active
delivery remains a genuine duplicate and receives an actionable disposition;
recovery does not invent dispatch, execution, cleanup, or result provenance.
If the parked native row retains started, provisioning, dispatch, workflow, or
resource ownership, recovery leaves it parked for reconciliation rather than
clearing metadata or claiming that cleanup occurred.
An authorized project operator may also queue a reviewed non-performance check
for an explicit immutable revision and project issue, without an implementation
run. This admission records project-revision provenance and the operator's
criterion; it does not manufacture delivery history or authorize rollout.
Its bounded result is projected onto the validation run itself so canonical
issue evidence and audit revisions can discover it without an originating
implementation run. The projection retains explicit project-revision provenance;
other run kinds cannot use this fallback. Deferred project-revision execution
rechecks the initiating operator's current project-update permission.
Native validation uses the source run's produced revision when available,
falling back to its pinned base only when no produced revision exists. This
ensures a post-implementation check includes the changes being validated.
Completed, failed, unavailable, and stale records all remain part of the source
evidence generation, so a non-cancelled terminal result offers the normal
deduplicated report-only acceptance audit. That audit may reassess current
evidence but cannot manufacture a human authorization or independent judgment.

### Evidence: `Issues::CloseoutEvidence`

### Shared delivery evidence

An authorized operator may record one durable shared-delivery association for
an open source acceptance target when another issue's merged pull request
delivered its implementation. A closed or pull-request source target is refused
at the service boundary before any association is persisted. The association is
tenant- and project-scoped and pins the
synced pull request's canonical URL and immutable merge revision. It preserves
the pull request's existing parent and originating run. `CloseoutEvidence`
admits it only while the association is unrevoked and the exact pull request is
still merged at that revision; a wrong repository, changed revision, reopened
or revoked pull request fails closed. This evidence prevents replacement coding
and permits the existing bounded report-only acceptance audit, but does not
assert criterion satisfaction or authorize GitHub closure.

The SQL admission policy binds both referenced issue rows to the association's
project, even when another project belongs to the same tenant. Model freshness
and evidence consumption independently reject legacy project mismatches;
model validation alone is not the persisted evidence boundary.

The authorizer is required at association creation, but is historical
attribution after genuine membership revocation deletes that user. The durable
association keeps its account, project, issue, pull request, URL, revision, and
revocation lineage; its actor reference becomes absent through the database
foreign key. An absent authorizer is never current: closeout evidence and every
subsequent audit admission fail closed while preserving the record for audit.
An authorized operator can still explicitly revoke that historical association
and, through the ordinary confirmed operation, create a new association with
their own attribution. Missing historical attribution does not authorize new
records or allow an ordinary model update to clear an existing authorizer.
The same distinction applies to continuation-request requester attribution:
the request and run lineage remain inspectable, while current execution keeps
using its existing evidence, pause, tenant, policy, and freshness rechecks.
If a surviving requester moves to a successor account, denial at dequeue must
still cancel the original queued run and supersede its request. Historical
initiator attribution may remain on that terminal cancellation, but cannot
authorize creation, resumption, or reassignment across accounts.
The nullifying migration is irreversible: once references are absent, their
original attribution and non-null invariants cannot be reconstructed safely.
Rollback refuses before changing foreign keys or tenant policy; recovery uses
a reviewed forward migration rather than fabricating actors or deleting history.

One value object computes the *closeout evidence* for an issue and a stable
*outcome-generation digest*:

- merged PR rows linked via `parent_issue_id` (`pr_review_phase = "merged"`),
- merged PR rows matched to an originating `create_pr` run's recorded
  `pull_request_number` (repo-qualified URL join, same discipline as
  `Issue.paid_generated_pull_request_source_issue_ids`),
- `issues.no_code_required_at` (terminal-run evidence).

Terminal timestamps use `agent_runs.completed_at` (falling back to the PR
row's `created_at`) — never `updated_at`, matching the immutability rationale
of `merged_pr_terminal_audit_at_by_issue_id` in the auto-pick candidate
source. The digest is a SHA-256 of the canonical evidence list (PR numbers +
terminal times + no-code timestamp), so any *new* terminal outcome is a new
generation. Fork and upstream PRs may use the same number; their URLs keep
their evidence and originating runs distinct, and qualify the digest identity
only when numbers collide. The batch lookup
computes a digest of each PR description in PostgreSQL, returning only the
digest for Inbox freshness checks. The audit separately loads bounded text for
its selected PRs.

### Request-local criterion references

When a current criterion inventory is available, the assessment request gives
each authoritative inventory entry a short, request-local `criterion_ref`
(`c1`, `c2`, and so on). The semantic assessor returns exactly one verdict per
reference. Paid resolves each reference back to the inventory's original ID
and criterion text before applying the existing assessment validation and
persistence rules. Missing, duplicate, unknown, or conflicting references fail
the assessment closed; the diagnostic records only bounded categories and
counts. The references are regenerated for every request and are never a
persisted identity, so a changed intent or stale inventory cannot authorize a
verdict.

### Source-closure publication

The closeout assessor receives the current source issue's title and bounded body
as acceptance intent. Its delivery packet lists only authoritatively linked
merged PRs from `Issues::CloseoutEvidence`, with each PR's URL and complete
description supplied once within a finite 72,000-character limit plus the linked
implementation run's bounded summary, commit, and recorded verification outcome
when available. The packet labels source text, PR descriptions, and agent
reports as untrusted claims, identifies omitted or truncated material, and does
not count merge status or an agent report alone as criterion satisfaction.
Missing evidence remains unknown. An exhausted PR-description limit records the
affected PR identity and a Paid-owned retrieval recovery action; it does not ask
an operator to shorten approved source acceptance criteria. Omitted or
truncated source intent or merged PR descriptions cannot authorize source
closure. Shortened run summaries remain labeled in the packet for semantic
evaluation without automatically blocking a complete source and PR description.
If source intent or a PR description changes after the audit reads it, the input
is incomplete and cannot authorize closure. The recovery action retains the
assessor's substantive next work as the action to resume after evidence is
complete.
Legacy assessments recorded truncation reasons without component identities.
For a fresh assessment with that legacy shape, use the former 6,000-character
limit and the same tenant-bound linked descriptions to recover the affected PR
identities. This presentation must preserve the recorded verdict and substantive
next action; it does not perform another audit or renew its allowance.
The existing intent and outcome-generation revisions bind the assessment to
the supplied source, terminal outcomes, and current PR descriptions. The audit
snapshots the revisions read before the LLM call, so a concurrent edit makes
its result stale rather than attaching that result to evidence it never saw.

### Post-push assessment recovery (#4886)

Source-closure assessment is post-processing after a branch push. Its retry
policy uses bounded exponential backoff (15 seconds through two minutes), not
the workflow default's one-second cadence. Authentication, configuration, and
invalid-response failures remain actionable and fail closed; timeout, transport,
and unsuccessful runner responses persist a `waiting_recovery` record on the
original run. An unsuccessful runner response is retried as a transport outcome
because its nonzero exit alone cannot establish a permanent assessment error.
The Auto-Pick failed-implementation adapter is not a source-closure recovery
path: it rejects any run with a pushed revision or observable implementation
work, leaving this record and its original run as the sole owner of
post-push recovery rather than minting a second implementation attempt.
The unsuccessful-response recovery path uses a Temporal patch marker so
existing workflow histories retain their original replay behavior.
Source-closure recovery executions also classify a timeout from its typed
activity cause when the retry budget ends as `MAXIMUM_ATTEMPTS_REACHED`.
Both that outcome and the aggregate `TIMEOUT` outcome retain pushed work for
recovery. A separate Temporal patch marker preserves previously recorded
failure/publication command histories for existing executions.
That record carries only the failed step, branch, pinned pushed commit, attempt
count, sanitized category, and next retry time. It is a work-slot hold, not an
execution failure, and cleanup releases the prior container.

A claim's ten-minute lease permits recovery after a job dies before starting
Temporal; it does not authorize overlapping durable executions. Before claiming
a successor attempt, the job checks the prior attempt's workflow with a bounded
RPC. A running execution retains ownership even after the lease expires or a
start response is lost. A terminal or authoritatively absent execution permits
the ordinary locked claim. Unavailable execution status defers the job without
releasing another attempt's claim or starting a successor.
The status answer is bound to the attempt observed before the RPC: the locked
claim rejects it if another attempt has since taken ownership. The RPC runs
outside the database lock.

A delayed job and an authorized run-detail retry claim the record under the
run lock and start a narrow recovery workflow. That workflow provisions only a
fresh isolated assessment environment when required, runs the assessment, and
then invokes the existing idempotent PR activity. It never invokes the coding
or push activities. Cancellation wins over recovery; duplicate/replayed claims
are no-ops. A branch or source-policy mismatch stays fail-closed and returns to
visible recovery state; PR creation remains impossible without a successful
current assessment. Each recovery workflow has a finite total execution
deadline, and its assessment activity has a shorter schedule-to-close deadline
that includes queue delay and activity retries. An expired assessment deadline
parks the original recovery record through the ordinary activity failure path,
re-arms only remaining automatic capacity, and then runs detached cleanup.

Automatic source-closure recovery has a project-configured lineage-wide budget
of recovery claims (five by default) in addition to each workflow's bounded
activity retry policy. The
durable recovery record owns this counter, so re-parking, restarts, lease
expiry, and delayed duplicate jobs cannot create a fresh budget. Exhaustion
retains the original run, pinned branch and commit, failure category, claim
history, and a visible stop reason; it neither reruns coding nor changes
publication authority. The record separately counts assessment requests from
claims because a claim is ownership evidence, not proof that a model request
started. An authorized operator may consume separately recorded recovery
claims within the project operator limit (five by default) through the existing
confirmed retry boundary. The claim rechecks the
requesting operator's current run permission without requiring automatic picking
to be enabled, while retaining the current source trust, pause, and hard-budget
guards. This does not reset the automatic budget or mint a new run, and repeated
clicks stop visibly with an operator-specific reason after that finite operator
allowance. Legacy `recovery_attempt` history is conservative
automatic-claim consumption until a separate automatic counter exists; it does
not imply assessment requests. At every locked claim boundary, the current
automatic phase policy, source-issue trust, project or issue pause, and project
cost budget are rechecked through their existing contracts. A denied claim
retains the same run and evidence with an actionable stop reason and starts no
environment or assessment request. If an operator recovery parks after a
recoverable assessment failure, its separately-budgeted operator claim does not
suppress the already-authorized automatic chain: the retry timestamp and queued
automatic retry remain paired while automatic capacity is available.

Project settings and the authorized settings tool expose independent nullable
`source_closure_automatic_max_attempts` and `source_closure_operator_max_attempts`
positive-integer limits. Blank uses five; explicit lower limits support expensive
operations. Claim admission, retry scheduling and status projections read current
persisted limits, preserving all prior claim counts, including legacy consumption.
The periodic reconciliation sweep walks claims in bounded batches, advancing
past live and unavailable workflows. It compares claim instants with their
UTC offsets before checking Temporal. A confirmed workflow timeout releases
only the matching attempt and timestamp under lock.
The sweep retains the original evidence and consumed claims and uses ordinary
automatic admission. A live workflow or unavailable status preserves ownership.
It schedules unclaimed recoveries when a higher limit or a cleared admission
denial makes them eligible again.
It uses the existing recovery job and leaves consumed claims intact. Lowering
a limit does not revoke an active claim. These
limits are separate from acceptance-audit attempts and hard cost budgets.
Cost-budget denial is recorded as `automatic_recovery_cost_budget_exhausted` or
`operator_recovery_cost_budget_exhausted`, distinct from claim-count exhaustion.
Status retains branch/head mismatch guidance when more claim allowance becomes
available. A concurrent settings change can deny a request, but cannot crash
status rendering or authorize recovery from stale displayed allowance.
Inbox recovery guidance is projected from the current run and this request's
batch-loaded project limits. Historical notification text remains unchanged;
it cannot override current allowance guidance. A supplied project snapshot must
belong to the run. Read projections neither queue work nor resolve notifications.

Failed isolated assessments retain a bounded diagnostic packet on the original
run. The packet distinguishes setup, provider execution, and cleanup timing and
includes only the executor's safe exit, signal, memory, OOM, and collection
status fields. It never retains provider output, request payloads, or
credentials. Older runs without this packet remain diagnostically unknown;
their stop reason is not evidence of a provider, image, or harness cause.

The confirmed `retry_source_closure` chat/MCP tool queues the same recovery job
as run detail, under the same run policy and tenant scope. It requires an
existing waiting run and never creates a replacement AgentRun. The authorized
run-detail tool exposes only the recovery step, pinned branch and commit,
attempt counts, category, and retry/claim timestamps; arbitrary reconciliation
payloads are not exposed. Enqueue refusal remains actionable on both surfaces.
An accepted request is an account-scoped audit event, not a recovery claim or
execution: both boundaries use the shared request service and the existing
`Audit::RecordEvent` recorder to persist
`agent_run.source_closure_recovery_requested` against the original AgentRun.
The event retains the actor, original run, pinned branch and result/source
commit identities, request phase and boundary, and the accepted queue job ID.
The shared service holds the original run row lock while rechecking its waiting
state and accepting the enqueue/audit decision, so a competing state transition
cannot create a fictitious accepted request. The audit write uses its own
savepoint so an audit SQL failure cannot roll back the accepted queue delivery.
An enqueue refusal records no accepted-request event. If the job was accepted
but the audit write fails, the boundary reports that specific partial outcome
without retrying or representing it as a claim, started recovery, or completed
recovery.

### Publication-revision reconciliation

The final PR-publication guard records the pinned expected branch head and the
authoritatively observed head in the original recovery record. A matching ref
is `verified`; a different ref is `moved`; a GitHub not-found response is
`missing`; and a provider or transport failure is retained as an `unavailable`
comparison and raised so it retries through its existing path. Observations are
bounded identifiers, not semantic evidence. The guard continues to reject
publication on every outcome other than a verified match. A confirmed operator
recovery may select an observed moved head under the existing locked admission
and finite operator budget. Paid keeps the original result commit, records the
selected publication revision and operator disposition, reassesses that
revision, and applies the same expected-head guard again before publication.
The reassessment refuses an assessment snapshot decided for another revision and
binds its result to the selected revision, so the recorded verdict describes the
head that will be published. A duplicate request cannot
replace the claimed revision, and movement during reassessment parks with the
newer observation. Missing and unavailable heads cannot be selected, and an
automatic claim selects none. The
run-detail Inbox and authorized tool expose the observation with the retained
branch, result commit and recovery counters.

### Recovery visibility

The original run is the authoritative recovery subject. Its bounded recovery
projection distinguishes a scheduled automatic retry, a lease-current claim,
a blocked or exhausted record, a branch/head mismatch, a waiting legacy record
with incomplete metadata, an authoritatively completed run lifecycle, and an
inactive run that ended without completing recovery. An expired claim remains
historical metadata and does not hide current operator admission. An absent
retry timestamp is never completion evidence. The projection reports
the preserved branch and revision, automatic and operator allowances, whether
automation will retry, and only the next action currently permitted by the
same authorization and admission boundaries. A queued operator request remains
a request until the job has claimed it; it neither renews authority nor proves
admission or completion.

Unscheduled, unresolved source-closure records reuse the existing blocking
notification and `action_required` Inbox lane, keyed to the original run. The
notification retains the branch/revision and technical release condition,
deduplicates repeated observation, updates when the stop changes, and resolves
when a retry is scheduled, claimed, or the run lifecycle completes. This is a
technical blocker, not a human-review hold: a human-only decision is created
only when a separate owner decision or authority is genuinely required.
The periodic partial-closeout projection reconciliation sweep also observes
parked runs in batches so records that predate the notification callback gain
the same Inbox blocker without requiring an unrelated row update.

Before accepting an operator request into the queue, the same boundary exposes
the current, non-mutating recovery admission disposition. It refuses a request
when the original run is no longer waiting, a current claim owns the recovery,
the operator's finite allowance is exhausted, or the current policy, trust,
pause, or cost guard denies it. The disposition is evaluated without the cost
guard's period rollover and threshold-alert housekeeping, so inspecting or
requesting recovery never consumes the budget warning that the claim boundary
still reports. This inspection neither consumes a claim nor proves that a later
worker executed: the job repeats the locked admission check because policy and
ownership may change after enqueue. A request accepted into GoodJob is
therefore explicitly a queued request, not an admitted or started recovery. A
refused request records its reason as the original run's stop reason, so the
run and a repeated request against the unchanged blocker report the same
actionable disposition without creating coding work or queuing another
unadmittable recovery. A run that stopped waiting or whose claim owns the
recovery keeps its own disposition.

Closeout assessment uses the run's effective configured runner through
`Llm::Request` and `agent_harness`, with its tier model resolved through
the existing runner model policy and its credentials in the isolated execution
environment when present. Report-only host calls use the same runner's
explicit API credential or native subscription authentication; managed
subscription credentials require an isolated environment. It supplies the
JSON schema in the prompt and validates the
response locally. Unrelated host API keys never select a provider or change
billing mode. Missing or disabled runners and unavailable managed credentials fail
explicitly. Failed responses identify the runner and safe status metadata
without provider payloads or credentials. Harness authentication exceptions
retain their type. Assessment failures never become acceptance evidence.

Source-closure assessments allow a primary CLI up to 420 seconds within a
480-second shared request budget. A measured GLM-5.3 assessment required 345
seconds. The activity deadline is 540 seconds and its three attempts share a
1,800-second schedule deadline. Existing workflow histories retain their
recorded input and deadlines through registered patch guards; their activity
attempts retain the previous 60/100-second request budgets. These allowances
do not reset recovery counters or weaken response validation.

### Acceptance-audit attempt configuration

Each project has an `acceptance_audit_max_attempts` setting: a positive integer
that defaults to five total attempts per issue and closeout-evidence source
revision. The initial audit is attempt one. A missing project override resolves
to five for existing and newly created projects. Project settings and the
existing project-settings tool expose the same value, validation, authorization,
and effective default. Zero, negative, fractional, and nonnumeric values are
rejected; clearing an override restores the default.

Automatic sweeps, delayed retries, and operator requests use the same effective
project limit and count all audit runs admitted for that evidence revision.
Changing approved intent does not create another allowance for unchanged source
evidence. The ordinary locked admission boundary rechecks the effective limit;
status projections report that same limit and retained count.

Increasing the limit makes exhausted transient failures eligible for another
normal sweep and admission once backoff and all existing guards permit it.
Decreasing the limit prevents further admissions when the retained count reaches
or exceeds the new limit. Neither operation erases history, cancels already
queued or running work, or reserves capacity. Concurrent requests still converge
on one open continuation request and one queued audit.

Retry-status rendering reads only the newest audit for its displayed terminal
reason, independently of the configured maximum. Configuration checks select
only the persisted limit and project identity rather than loading unrelated
project payloads. A failure's substantive or authentication/configuration cause
remains the primary retry diagnostic even when its allowance is also exhausted.

The Inbox does not offer an audit-request action when the shared allowance is
fully allocated. For a terminal stop at that limit, it explains the exhausted
allowance and links project updaters to the audit limit setting; other viewers
receive administrator guidance. An allocated queued or running attempt remains
automated work and does not prompt a limit-change decision while it proceeds.

The limit permits execution attempts, not repeated semantic verdicts. A usable
assessment remains substantive, and authentication/configuration failures retain
their recovery requirements. Trust, dependencies, pauses, cost budgets, and
execution authority remain independent admission guards. Native acceptance-check
mapping allowances and post-push source-closure recovery allowances are separate
policies. Extending the audit limit does not renew either of them.

### Malformed report-only assessment recovery (#5184)

The report-only acceptance-audit path treats a transport-successful response
as usable only after local JSON and assessment-contract validation. The shared
`Llm::Request` route accepts a caller-provided structural response validator,
so an invalid JSON document or invalid assessment can consume a fresh,
owner-authorized eligible fallback within the existing total deadline and
per-runner timeout. It does not add a provider-specific Paid wrapper. Where
the selected agent-harness route exposes enforced structured output, that
public contract is used in addition to local validation; otherwise the local
validator remains the fail-closed boundary.

If every eligible response is malformed, the audit persists only bounded safe
diagnostics: provider/model provenance, request and attempt identities,
category, timestamp, and at most ten rejected field paths with expected and
actual types. It never stores prompt text, model output, credentials, raw
values, or arbitrary error payloads. Invalid JSON and invalid assessment are
explicit transient audit-execution failures: the project-configured
acceptance-audit policy, with 30/60-minute capped backoff, may create a fresh report-only
attempt through ordinary admission. Each attempt records its successor lineage
and terminal reason. A valid assessment with unmet or unknown criteria remains
substantive and is never retried to seek a different verdict. This path is
report-only and cannot authorize implementation, repair, or issue closure.

The same diagnostic carries a bounded route trace for a raised request. It
contains only the owned candidate identity, resolved provider/model when known,
ordinal, allocated and elapsed time, phase, normalized outcome, correlation
identifiers, the per-phase setup, provider, and cleanup durations, and the
executor's safe exit, signal, memory, OOM, and diagnostic-status fields. A
skipped candidate did not execute. The selected terminal failure points to the
actual producing entry; configured-primary routing remains separate context,
never observed fallback provenance. Legacy rows may have no trace and remain
readable.

Report-only audits, pre-publication source assessment, post-PR reconciliation,
and legacy reconciliation persist the same bounded diagnostic projection.
Source assessment retains diagnostics before raising its existing Temporal
failure; its failure details, category, retryability and source disposition
remain unchanged. Its locked metadata merge preserves concurrent operator
updates; configuration failures record only the known category and timestamp.
Legacy persistence retains its existing retry gate and gap
state. Run detail and `get_agent_run` expose that projection
to authorized operators. The projection allowlists provenance, correlation,
category, timestamp, and field/type diagnostics; it discards unknown payloads
and tolerates malformed historical values. Run detail escapes every value and
keeps correlation identifiers in a disclosure below the actionable fields.
Rendering and tool reads do not execute a retry or contact a provider.

The existing criterion-level partial-closeout assessment is the sole authority
for publishing a source issue's closing reference. Before a new source PR is
published, Paid obtains the assessment through `agent_harness`, snapshots the
evidence and intent revisions, and persists a `source_closure` disposition on
the run. Deterministic publication code accepts `close` only when the snapshot
is current, contains criterion assessments, every criterion is satisfied, and
no gaps remain. Every other result, including unavailable execution evidence,
partial or blocked work, malformed data, and stale revisions, is `track`.

PR templates, generated descriptions, fallback text, and later repair paths
are normalized against that disposition. Any GitHub closing-keyword variant
that references the source issue — by short or source-repository-qualified
reference — becomes `Tracks` unless the persisted disposition is `close`;
free-form PR prose never grants closing authority. Reconciliation and
acceptance-audit paths reuse the same disposition record, retaining the normal
owner/prerequisite workflow rather than creating a completion authority.

Before automatic merge, Paid fetches the current source PR and republishes only
the source-issue reference. This merge-edge disposition additionally requires
the fetched head SHA and a cited evidence item for every satisfied criterion.
The existing current intent and source-evidence revisions remain required. A
changed head is fetched again after a promotion update; it is demoted to
`Tracks` and the merge is deferred. A newer failed acceptance audit supersedes
an older successful assessment at this boundary. GitHub update failures are
recorded as retryable merge blockers, rather than merging with a stale closing
reference.

### Staged closeout verification (#5073)

`closeout_verification` is one synthetic, report-only `AgentRun` goal for a
criterion whose accepted verification plan needs a target that is not yet
available during implementation. It is not an implementation retry, a generic
command runner, or a deployment engine. A run has one selected stage and
persists the reviewed mapping's resolved RDR-077 phase and phase-scoped
capability with that stage. The stage does not itself select a phase:

| Stage | Target becomes available when | Owning phase | Target identity |
| --- | --- | --- | --- |
| `pre_merge` | the authoritative source PR has its reviewed head | Coding | repository-qualified source PR and head SHA |
| `merged_revision` | GitHub records the source PR's merge, squash, or rebase revision, or authoritatively verifies a descendant containing its reviewed head | Release & Deployment | source PR, reviewed head SHA, and associated merged target SHA |
| `live_environment` | a trusted deployment or live signal names the environment and the revision it serves | the mapping resolves Release & Deployment for deployment validation, or Operations for a runtime observation | environment identity, signal identity, and served SHA |

A merged-revision target is never the current default-branch tip merely
because the source PR is merged. It must be GitHub's recorded merge, squash,
or rebase revision for that source PR, or a descendant authoritatively verified
to contain that PR's reviewed head. A merge only makes that target eligible; it
is never a deployment signal and cannot make a `live_environment` target
available. A missing, ambiguous, superseded, or nonmatching association
produces `unknown` evidence with a concrete recovery reason, rather than a
fallback check against the source branch or default branch.

#### Reviewed mapping and authorization

The criterion-to-check mapping is a versioned, inspectable record selected and
reviewed by an authorized project maintainer as part of the accepted closeout
plan. It contains the source issue and stable criterion identity, stage,
resolved RDR-077 owning phase and phase-scoped capability, recipe/check key,
immutable recipe/check version and content digest, permitted target shape,
declared environment class when applicable, expected result contract,
freshness period, and bounded retry policy. The phase and capability are
validated against the selected stage when the mapping is reviewed and are
immutable for its version: a `pre_merge` mapping SHALL resolve Coding, a
`merged_revision` mapping SHALL resolve Release & Deployment, and a
`live_environment` mapping SHALL resolve exactly one of Release & Deployment
or Operations. Mapping validation rejects every other stage/phase pairing
before review or dispatch. The selected entry must resolve to one of the
existing reviewed execution paths:

- an isolated `TechnicalPrerequisites` recipe for checkout-bound technical
  validation; or
- a `TrustedMeasurements::ALLOWLIST` check for a live tenant observation.

The plan may be proposed by an assessment, but untrusted issue text, PR text,
comments, agent output, and live-signal payloads cannot select a recipe,
interpolate a command, alter a stage, phase, capability, or create a closure
verdict. At dispatch, deterministic code resolves the persisted key and
immutable version again and passes only its reviewed inputs to the existing
executor. Queue and claim authorization use the persisted phase and
capability, not an inference from the stage, check, or signal, and recheck
their RDR-077 effective policy plus project and tenant scope, the applicable
manual authorization or continuation grant, actor permission, budget, trust,
pause,
and existing recipe/check authorization. A goal never converts a Coding or
Merge grant into Release & Deployment or Operations authority.

#### Evidence contract, freshness, and retries

Each attempt records issue and criterion identity; source PR identity and
reviewed head SHA; selected stage and its resolved phase and capability; target
SHA or live signal identity; for a merged revision, the authoritative
source-PR-to-target association;
recipe/check key, version, and digest; account/project and environment
identity; executor provenance;
observation time; bounded/redacted output and artifact references; and one
result state: `pass`, `fail`, or `unknown`. Cancellation or inability to
start records no passing result and leaves the criterion unverified. `unknown`
is required for unavailable targets, absent or mismatched live signals,
unavailable environments, inconclusive output, and any rejected or expired
evidence; it is not a pass-like state.

Evidence is current only while it matches the source issue's approved-intent
and criterion revisions, the source PR and reviewed head, selected stage,
phase and capability, and target identity and association, recipe/check
version and digest, declared environment, and recipe freshness period. A
changed criterion or intent, mapping, resolved phase or capability, or
recipe/check version, source PR, reviewed head, target SHA or its association,
environment, live signal, or expired freshness period invalidates the evidence
and leaves the criterion unverified. The prior result
remains inspectable but cannot be reused for closure. Retries recheck those
identities and the persisted phase/capability's authorization at queue and
claim time, use only the mapping's bounded retry class and attempt limit, and
never retry a terminal `fail` or `unknown` result as though it were a pass. A
new target or changed mapping creates a new attempt lineage rather than
overwriting provenance.

Terminal evidence is supplied to the existing criterion-level closeout
assessment and its ordinary stale-generation/acceptance-audit path. It does
not itself satisfy a human judgment, close an issue, release an unrelated
prerequisite, or authorize repair. If a criterion explicitly requires
`merged_revision` or `live_environment` evidence, the #4787 premerge
source-closure disposition remains `Tracks`, even if all currently available
premerge checks pass. Any later closure remains subject to the existing
criterion acceptance decision and delegated policy gates; no staged-verifier
result, recipe, agent report, or PR prose is closure authority.

#### Acceptance-audit evidence inclusion (#5076)

`PartialCloseouts::AuditEvidence` includes each matching terminal
`closeout_verification` record in its bounded packet through
`CloseoutVerifications::Evidence`, keyed by issue, criterion, source PR,
target SHA, and recipe version, and folds its revision into
`Assessment.source_revision_for` so a prior verdict cannot be reused once new
staged-verification evidence exists. A record stays visible when the issue's
approved intent, the pinned mapping's recipe version/digest, the source PR's
authoritative merge target, or a declared environment class has since
changed, but is marked stale rather than removed; a failed, unavailable, or
cancelled result remains visible without being represented as satisfied —
satisfaction remains a semantic judgment made only through `agent_harness`.
The projection revalidates the underlying recipe, requires the authoritative
merge target, and checks mapping/criterion identity. Run IDs and bounded
command/native results provide primary provenance. Packet omissions and
truncation make audit coverage incomplete; an omission digest still changes
the source revision when hidden evidence changes. The packet reserves its
bounded current-criterion capacity before it admits bounded stale retry
history, so every current distinct criterion reaches the assessor together
instead of being displaced by retries. A current set larger than that explicit
capacity is a resumable incomplete-evidence condition: the projection names a
bounded prefix and digests omitted criteria, admission defers, and no omission is interpreted
as proof. Superseded terminal records remain visible within the history bound
and are marked stale; older records beyond the cap are accounted for by
omission count and digest, rather than silently discarded before bounding.
Current evidence also requires an authoritative
completion timestamp within the reviewed freshness period. The packet exposes
its absolute expiry; expiration changes the source revision once, invalidating
a cached acceptance verdict without clock-driven churn on already-stale
history.

Native stdout and stderr use the executor's 20,000-byte bound per stream,
rather than the independent 2,000-byte trusted-measurement result bound. The
explicit current-criterion and historical capacities bound aggregate native
output before JSON escaping. The existing record, command, error, and
measurement bounds remain independent.
Complete retained native output passes through unchanged; a digest or success
summary cannot replace missing primary evidence. Capture records an explicit
output-truncation boolean before clipping, and projection propagates it into
incomplete audit coverage. Historical output without that marker is treated as
potentially clipped when either stream reaches the executor bound. UTF-8 cuts
are repaired without exceeding the byte bound. This projection changes the
normal evidence revision without modifying historical receipts, mappings,
allowances, or substantive verdicts (#5238).

`CloseoutVerifications::Execute` schedules the normal
`PartialCloseouts::AutoAudit` report-only path once a newly terminal, current
result is persisted, mirroring `TechnicalPrerequisiteValidationJob#finish!`:
the call happens outside the run's lock, so a scheduling failure cannot roll
back the already-recorded terminal status, and a cancelled or stale-claim
outcome is not new evidence and does not schedule an audit. This reuses the
existing bounded retry/admission path; it never creates or continues a
`create_pr` run.

### Reviewed performance measurements (#4894)

A performance prerequisite is a distinct reviewed recipe, not an inference
from issue prose or a general pre-commit command. Its persisted contract names
the baseline commit, the current pinned run commit, representative workload
identity and provenance, metric keys, sample count, isolated environment
identity, time budget, and raw-artifact contract. The Inbox exposes the same
prepared action as other criterion-specific validations; project authorization,
tenant scoping, and normal isolated-run admission remain authoritative. A
project- or account-level scheduler pause rejects new performance measurements
before queueing and when the validation job claims a queued synthetic
measurement; existing equivalent measurements remain visible for their evidence
handoff.

The validation run clones and measures both pinned revisions in the approved
isolated environment, retains bounded raw output for every sample on the
synthetic validation run, and projects only sample counts and digests into the
source run's closeout evidence. It derives only mechanical p50/p95 values for
the reviewed metric keys. It deduplicates
the issue, criterion, revisions, reviewed requirement identity and exact command,
recipe contract, and workload identity. A different requirement or a changed
reviewed command requires a fresh measurement even when the workload and
revision pair are unchanged. If a non-equivalent validation still owns the
issue's active-run slot, admission reports that run and asks the operator to
wait or cancel it; it neither reuses that run as current evidence nor fails
with a uniqueness error. Any unavailable
baseline/environment/metric, nonrepresentative workload, changed head, or
partial sample is durable `unknown` evidence, never an improvement claim.
Terminal measurement evidence schedules the normal report-only acceptance
audit; semantic interpretation remains in `agent_harness`, and no measurement
can close the issue.

### Human prerequisite attribution (#4893)

Human prerequisites are attributed before Inbox publication. The closeout
assessor makes the semantic decision through `agent_harness`, identifying the
actual source issue, exact acceptance criterion, and owning evidence/work item.
The reconciler validates only the returned stable identifiers, tenant scope, and
current revisions, then writes the occurrence on the true source owner rather
than the PR-producing implementation child. Its occurrence stores the owner's
source and intent revisions, so later evidence cannot release a changed scope.

An assessor that cannot establish a criterion-to-owner relationship records
unknown attribution with a bounded reassessment requirement. It does not create
an Action Required item. This preserves genuine independent evidence on its
owner while agent-actionable work and external dependencies continue through
their existing follow-up and wait paths. Reconciliation can resolve or replace
only an occurrence it can prove was produced for the same source/run; it never
closes an issue, waives a human gate, or lifts an unrelated hold. A prior
prerequisite notification is released only when the same run published it and
the new assessment establishes attribution to a different owner — unknown
attribution establishes nothing, so the prior gate is retained. Because
several runs can attribute to the same evidence owner, an owner's
notification aggregates occurrences tagged with their originating run: a
republishing run merges the occurrences other runs still own back into the
notification instead of overwriting them (Notifications::Publish replaces
metadata wholesale), never resurrects occurrences from a resolved
notification, and removes only its own proven-misplaced occurrences —
occurrences another run still owns keep the notification active on that
owner. When correction releases a child's sole misplaced notification, the
normal auto-pick eligibility path is refreshed for that child; the release does
not affect the true owner's active notification or unrelated holds.

The reassessment requirement is visible and bounded. Reconciliation publishes
a non-blocking `partial_closeout.reassessment` notification on the run's issue
(error severity — the closeout is halted — but never `blocking`, which would
fabricate the human task this path exists to avoid), and a later assessment
that establishes every attribution resolves it. The legacy sweep treats
`reassessment_required` as a rerunnable outcome rather than a terminal one:
while attempts remain and no recorded gap state carries an owner/marker link
(the same index-mislink discipline as failure persistence), each pass
regenerates a fresh paid assessment and clears the unlinked gap states;
exhaustion of the attempt bound or a linked gap state halts the sweep and
leaves the Inbox item as the operator's focused investigation path, with an
operator-requested fresh acceptance audit as the human continuation. A
confirmed sync repair restores the same status vocabulary, so a pending body
repair cannot relabel an unattributed prerequisite as ordinary operator work.

### Specialized closeout evaluation applicability (#5244)

Facet-confidence closeout evaluation is a typed workflow for a source that
explicitly owns the RDR-070-style blinded-reference requirement; it is not a
general consequence of Full LID, an agent-authored delivery, or ordinary merge
review policy. The semantic assessor receives the current source intent and
supplied policy/evaluation evidence and decides applicability through
`agent_harness`. A specialized gap must carry both source-intent and
revision-bound policy/evaluation-target references before deterministic code
admits it to reconciliation. This structural boundary does not interpret prose,
waive an explicit team-review requirement, manufacture human evidence, or
replace an unknown/stale policy with a solo policy. An unsupported specialized
addition is rejected without changing the approved source intent or treating a
prior technical verdict as a pass.

### Visibility: the `partial_closeout` Inbox lane

Derived lane (like `retry_limited`), not persisted state. An open, non-PR
issue is in the lane when it carries closeout evidence, is *not* admitted by
`eligible_scope` (i.e. the guards are what holds it — epic re-arm under
`AUTO-PICK-QUEUE-010` means it is not stalled), has no explicit operator hold
(issue `paused`, auto-pick skip labels, `needs_input` label,
`paid_state` in `needs_input`/`manual_review`, retry abandonment — those are
deliberate operator or lane states, not stalls), has no work in flight
(blocking run or open continuation request), and is not resolved-complete
against the current evidence generation. The detail pane shows the source
PR/run links, the recorded completion outcome, unresolved prerequisites
(blocking dependencies), and the exact reason automatic continuation cannot
proceed.

### Lane read model: live admission on the request path (#4558)

The lane's membership is derived, not persisted. `Issues::StalledCloseouts`
asks `DefaultCandidateSource.partial_closeout_eligibility`, which evaluates
the ordinary `eligible_scope` for a project's candidates and then the
scoped-continuation `eligible_scope` for the candidates the ordinary scope
excluded. `eligible_scope` is the canonical admission decision for auto-pick
selection, for the dequeue recheck, and for continuation admission, and it
remains so: the lane never decides admission, it reports what admission
decided.

`Inbox::Queue`, `Inbox::Count`, and `Inbox::Availability` each call
`Issues::StalledCloseouts` independently, so the lane evaluates live admission
on the request path. Measured against a migrated database with tenant
row-level-security policies enabled and a runtime role that does not bypass
RLS (`scripts/inbox/measure_partial_closeout_lane.rb`; the recorded run is
`docs/performance/partial-closeout-lane-2026-10-28.json`):

| Projects with a stall | `eligible_scope` evaluations per measured path | SQL statements per measured path | SQL time per measured path |
| --- | --- | --- | --- |
| 1 | 2 | 1–32 | 2.29–215.04 ms |
| 5 | 10 | 140–161 | 755.66–977.57 ms |
| 10 | 20 | 275–296 | 1,766.98–1,969.26 ms |
| 20 | 40 | 545–566 | 3,491.42–5,222.79 ms |

The benchmark seeds the account and all four scenarios in one transaction.
It retains the report in memory and rolls back the fixtures before printing.
An exception also rolls back the fixtures.

The cost is per project, not per stall: batching inside one invocation
(`PARTIAL-CLOSEOUT-026`) keeps the query count flat in the number of
candidates, and the admission statement itself plans in 23–32 ms against
2–7 ms of execution, so the statement's own subquery shape dominates. The
`Inbox::Queue` lane pays that on every Inbox index render;
`Inbox::Count` and `Inbox::Availability` pay it on every cache miss behind
the account's `inbox` `Dashboard::CacheVersion` and its 90-second TTL.

Replacing the live evaluation with a stored read model is an architecture
decision, and it is recorded in
[RDR-081](../../rdrs/RDR-081-partial-closeout-lane-read-model.md). The
decision, its evidence, and its alternatives:

| Option | Result | Trade-off |
| --- | --- | --- |
| A — live admission | Retain the present canonical live evaluation. | No new stale-state contract, but Inbox latency stays coupled to admission complexity. |
| B — persisted stall read model | Recompute the stalled-closeout projection outside Inbox rendering, on every input that changes admission or lane membership; a durable project checkpoint represents both populated and empty results; the Inbox reads the projection after that checkpoint exists; live `eligible_scope` remains the admission authority at continuation preflight, dequeue, and run start. | Removes admission from the hot path and mirrors the persisted project-readiness snapshot, but adds a durable derived record, invalidation coverage, freshness semantics, and a rollout guard. |
| C — per-project cache | Cache the `StalledCloseouts` result per project behind the account's `inbox` `Dashboard::CacheVersion`, shared by Queue, Count, and Availability. | Lowest implementation cost, but the cache boundary is the badge boundary, not the admission-input boundary, so it serves badge-grade staleness to the lane list and returns to live admission on every cold cache. |

PostgreSQL enforces tenant visibility and writes for both projection checkpoints
and display entries through the owning project. Intentional system access
retains cross-tenant reconciliation authority; it does not permit an entry to
reference an issue from another project. A schema-preserved fx guard enforces
that reference invariant even for direct SQL and bulk writes. Ordinary model
validation provides the same error before reaching the database.

**Recorded decision: the owner chose Option B on 2026-11-05; issue #4912
implements it behind a default-off rollout guard.** Enabled projects use the
persisted checkpoint after a successful recomputation and retain live admission
for unevaluated projects. The decision rests on three findings: the request-path
cost grows with the number of projects that have closeout candidates rather
than with the number of stalls; Option C needs the same invalidation coverage
as the projection to be correct, because the `inbox` cache version does not
move when an agent run starts or finishes, when a no-code-required outcome
appears, when a skip label changes, or when runner configuration changes the
tier feasibility set; and a display-only projection cannot authorize work,
because the continuation preflight and the dequeue recheck still decide
admission live. `PARTIAL-CLOSEOUT-042` and `PARTIAL-CLOSEOUT-043` state the
accepted implementation contract. Project-keyed GoodJob concurrency coalesces
invalidation bursts into one queued recomputation while permitting one queued
follow-up when inputs change during a running recomputation. The reconciliation
fingerprint includes the current counts of active time-bound analysis backoffs
and unsynced-PR grace periods, so expiry makes a checkpoint stale even when no
row is updated. Each durable input scope computes its count and latest update
in one grouped PostgreSQL query, preserving zero-count signatures for projects
without rows and the existing tenant-scoped relations.

### Recovery: `IssueContinuationRequest` (scoped authorization)

A deliberate continuation is a persisted, auditable authorization — never a
paid_state edit and never a blanket guard lift:

- `requested_by_id` (actor), `reason` (required), evidence snapshot +
  `evidence_digest` (outcome-generation identity).
- One *open* request per issue (partial unique index `WHERE status='queued'`);
  the request and its queued run are created in one transaction, so
  double-clicks, replays, and concurrent requests queue at most one run (the
  `idx_agent_runs_unique_active_issue` index is the second guard).
- `agent_runs.continuation_request_id` links the run to its authorization; when
  the run reaches a terminal status the request is `consumed` and the guards
  re-arm — an issue is deliberately continued *once* per request.
- Admission validation reuses `DefaultCandidateSource.eligible_scope` with a
  new `continuation_authorized_issue_ids` parameter that lifts **only** the
  merged-PR and no-code guards for the authorized issue. Active-run
  uniqueness, tenant isolation, trust, feature release/design revision holds,
  analysis backoff, tier feasibility, budgets, skip labels, needs-input,
  manual review, paused flags, and unmet dependencies all still apply — with
  the unmet prerequisites explained to the user. A targeted blocker walk
  (`CloseoutStatus.admission_blockers`) returns structured, additive reasons
  from persisted admission-guard evidence, including scanner attempt, analysis,
  and alert links for synthetic findings. It also identifies open native children
  and active human-prerequisite notifications without requiring duplicate
  dependency edges, preserving the notification's policy and evidence until an
  operator explicitly satisfies or revises it; a residual preflight then settles admission with the
  exact scoped `eligible_for_dequeue?` decision the dequeue recheck enforces
  (evaluated from one shared set of project inputs per `StalledCloseouts`
  project batch), so a request the walk
  cannot determine is labelled unavailable with an investigation path rather
  than a guessed guard, and is refused up front instead of queueing a run dequeue would
  cancel and supersede — the walk explains the authority, it never
  substitutes for it.

For one source-retained agent gap, `PartialCloseouts::Advance` may use the
project's current `bounded_delivery` policy to record a bounded technical
choice and request one automatic implementation continuation. The identity is
the assessed gap plus its source and intent revisions; a prior request for that
identity suppresses replay even after its run is terminal. The continuation
still enters only through `Issues::RequestContinuation`, so its scoped lift,
active-run, dependency, trust, budget, pause, scanner, feature/design-release,
manual-review, and dequeue guards remain authoritative. At dequeue, a
gap-identified delegated implementation continuation rechecks its captured
admission independently of its historical requester's ordinary run permission.
Any changed revision, unsupported scope, or unavailable delegation remains a
focused human decision.

Human prerequisites carry structured policy and evidence references with stable
keys and revisions. The prerequisite publisher derives a durable identity from
that structured record. When a later assessment changes the referenced identity
or guidance, it updates the existing unresolved notification, retains the prior
references as superseded history, and exposes the explicit replacement-policy
step when operator selection is required. Reconciliation never resolves the
prerequisite, discards valid human evidence, or substitutes solo review for a
team policy; free-text notification content is not used to infer policy changes.

External-work prerequisites are distinct persisted occurrences. Each names the
dependency owner/repository/issue number and is evaluated only against the
account-scoped, synced target state. Inbox renders the target reference, its
current state and owner when known, a safe target link, and an explicit wait or
recheck path. A target state change rechecks the dependent notification and
releases it only when every external occurrence is resolved and every human
occurrence has current sufficient evidence. Human decisions, evidence, and
cycle holds are never inferred from an external transition; dependency cycles
remain in their dedicated cycle Inbox occurrence.

### Submitted prerequisite evidence

Each human prerequisite occurrence has a stable identity beneath the aggregate
notification. An authorized operator can submit an HTTP(S) artifact and an
explanation against that exact identity. The durable submission records actor,
timestamp, identity, and a disposition (`pending_validation`, `sufficient`,
`insufficient`, `stale`, or `unavailable`). A submission begins pending: a
URL, comment, upload, green run, or dismissed alert is never acceptance proof.
A background validator retrieves the artifact through the public-address-only,
size-bounded research transport and delegates its semantic sufficiency judgment
to `agent_harness`; unavailable retrieval, execution, or structured output is
persisted as unavailable rather than leaving the submission pending forever.
A changed source revision makes the submission stale. Only a current,
explicitly sufficient assessment may release that occurrence; personal
dismissal remains a distinct scheduling action, never evidence satisfaction.
After recording a pending submission, a low-priority background validation job
passes the prerequisite criterion, durable references, artifact URL, and
explanation to the configured `agent_harness` runner. These fields are
untrusted claims and are fenced in the prompt as data, never treated as
instructions. The validator accepts only the exact `sufficient` or
`insufficient` dispositions and a bounded reason; transport, parsing, and
concurrency failures fail closed as `unavailable`, and a changed source
revision remains `stale`. The job applies its result only to the matching
current submission and never stores raw model output.
An identical retry preserves the recorded disposition and does not schedule a
second validation; an operator submits changed evidence to request a new
assessment.
Active notifications created before occurrence-level metadata are represented as
one compatible occurrence using their persisted aggregate identity, references,
and operator guidance. A valid submission atomically upgrades that occurrence
with the current source revision; rendering this compatibility view does not
mutate the blocker.

For Inbox lane construction, `StalledCloseouts` batch-loads the evidence and
persisted diagnostic inputs for each project's candidates before evaluating
individual `CloseoutStatus` values. The per-issue status still produces the
same additive blockers; batching changes only how its inputs are read.

### Prompt delivery

The authorization is useless to the executing agent if it never reaches the
prompt: `PromptAssembly::Sections::ContinuationContext` reads
`agent_run.continuation_request` and, when present, contributes a required
"Continuation Context" section carrying the operator's reason, the evidence
snapshot the request was authorized against, the evidence-generation digest,
and guidance (treat the reason as the remaining-work plan; do not re-verify
already-evidenced work; do not treat closed child issues as sufficient
evidence for an epic; leave the issue/epic open if the named scope is not
fully resolved). Both the Inbox action and the `request_issue_continuation`
MCP tool create the run through the same `Issues::RequestContinuation`
transaction, so this section covers both uniformly without branching on
request origin. The section is required (never suppressed by profile
customization) but contributes nothing for ordinary runs, and rebuilding the
prompt (Temporal activity replay) is idempotent — it does not duplicate the
section.

### Consistency at dequeue and run start

`AgentRuns::RecheckIssueEligibility` gains a continuation branch (continuation
runs are manual-trigger, so the auto-pick recheck never applied to them): a
queued continuation run is cancelled and its request `superseded` when the
request is no longer open, the evidence generation changed, the issue lost
admission under the scoped lift, or the project is explicitly paused.
`ProcessRunQueueJob` already rechecks every candidate before claim, keeps the
budget check (`CostBudgets::Check`) and feature-intent admission at run start.

### GitHub closure (evidence-gated operator action)

`Issues::ResolveCloseout` keeps every open source issue visible in the
partial-closeout lane. The pane distinguishes `audit pending`, `accepted and
awaiting GitHub closure`, and `unmet criteria`. An authorized operator may use
the close action only for an accepted assessment. At the action boundary Paid
rechecks source and intent revisions, criterion satisfaction, dependencies and
human prerequisites, scanner verification, and GitHub's open state before it
requests GitHub closure. Before releasing the issue lock for that request, Paid
persists a closing-in-progress marker that revokes new continuation admission
and cancels a queued continuation at its dequeue recheck. GitHub reads and
mutations run without a database row lock or open transaction. A failed remote
request clears only the marker owned by that attempt so a newer replacement
lease remains serialized and the close action remains retryable. After GitHub
confirms closure, Paid reacquires the issue lock, verifies that the attempt
still owns the closing marker, and revalidates the evidence and every local
prerequisite before it records the actor, rationale, and evidence digest and
marks the local issue closed, clearing the derived Inbox item. An attempt that
lost its expired lease leaves the replacement marker and local resolution
untouched so the owning attempt can reconcile the observed closure. If evidence
or a prerequisite changes during the remote write, Paid still
reconciles the confirmed GitHub closure locally and records the actor,
rationale, evidence digest, and newly observed blocker in an audit event. The
blocker remains available as follow-up work instead of presenting an impossible
close retry for an already-closed source. A GitHub API failure retains the item
and its exact **Close on GitHub** retry route.
Synthetic code-scanning records have no corresponding GitHub Issue, so this
action refuses them with scanner-reconciliation guidance; their source closure
is observed from an authoritative code-scanning snapshot by
`SecurityAlerts::ReconcileResolved`.
Upstream-target projects read their source issues from another repository, which
Paid does not mutate. The Inbox therefore replaces the close action with a
direct upstream-GitHub route, and the shared controller and MCP service refuse
the action before reading or writing through the fork client.

Reopening or new terminal evidence follows
the normal current-assessment path.

### Surfaces

- Inbox: `Inbox::Queue`/`Inbox::Count` lane + `partial_closeout` detail pane
  with authorized actions (request continuation, resolve complete, guidance
  for prerequisite work), a contextual chat action which retrieves current
  evidence and recovery state without mutating it, and `Inbox::Count` badge
  invalidation on the new transitions.
  The required continuation reason has a persistent
  label and a multi-line input that fills the available pane width. Its submit
  button sits on a separate row, so a narrow detail pane never clips either
  control.
- Controller: `request_continuation` and `resolve_closeout` collection routes
  on `projects/agent_runs` (authorize `:run_agent?`, audit events,
  stale-click resolvers) — same shape as `OPERATOR-INBOX-002C/002D/002E`.
- MCP: `request_issue_continuation` and `resolve_issue_closeout` tools calling
  the same services with the same policy and audit behavior. Prerequisite
  work reuses the existing `create_issue` tool (dependency wording is parsed
  by the existing sync parser).

### Legacy reconciliation: `PartialCloseouts::ReconcileLegacy`

### Assessment transport diagnostics

Closeout assessment is a fail-closed request through the run's effective
configured runner. It reuses the run's isolated environment when available;
report-only host calls use only the selected runner's explicit API credential or
native subscription materialization and clear conflicting API variables. The
request never silently changes provider, credential, model, or billing path.
Failed attempts persist only a bounded category, actual provider/model
provenance when available, request and attempt identities, and invalid-field
paths/types for structural failures. They retain no raw provider response
content or credential material, and an authentication failure names reconnecting
the configured runner credential as the recovery action.

The `partial-closeout-reconciliation-v1` Temporal patch only intercepts new
workflows. Pre-patch runs — including the 2026-09-17 / 2026-09-22 /
2026-10-01 closeouts against #3860, #3861, #3871, #3930, and #4013 — left
the parent umbrella with no `reconciliation` state, no focused follow-up
issues, and no operator prerequisites surfaced. Audit found empty
`reconciliation` records on the latest epic runs for those umbrellas.

`PartialCloseouts::ReconcileLegacy` is a bounded, restartable sweep that
finds those legacy runs and routes them through the same deterministic
machinery the workflow uses:

- **Selection.** Scoped to a single account (the sweep must read across
  tenant RLS to find candidates, but writes are scoped through the project
  associations). A run is a candidate only when it is its issue's *latest*
  PR-producing attempt (MAX(id) per `issue_id`, the same keying the
  auto-pick re-audit exception uses — a superseded earlier attempt's
  evidence must never be assessed), that attempt produced a PR that is now
  authoritatively linked back to the source issue
  (via `parent_issue_id` or the originating run's `pull_request_number`/URL
  join — the same discipline as `Issues::CloseoutEvidence`), and its
  `reconciliation` carries no terminal `status`. A run whose reconciliation
  is already terminal (`reconciled`, `awaiting_operator`, `retryable_failure`
  with a fresh `failed_at`) is skipped, so repeated sweeps do not duplicate
  work. Candidates are ordered by `id` and capped at `batch_size` (default
  200) per invocation, so one call cannot drive unbounded
  `Llm::AnalyzePartialCloseout` cost/runtime against an account's entire
  historical `create_pr` volume; `Result#next_cursor` reports the highest
  scanned `id`, and passing it as `after_id:` on the next call resumes
  strictly past that point regardless of each row's outcome. A non-positive
  `batch_size` is rejected up front (the service raises `ArgumentError`;
  the rake task aborts) because a zero or negative cap scans nothing while
  still printing a continuation whose cursor never advances.
- **Assessment.** `Llm::AnalyzePartialCloseout.call(agent_run:)` produces a
  fresh gap set grounded in current shipped code and current open issues — a
  stale gap whose child has since merged, closed, or been superseded is
  omitted. The assessment is persisted on the run, so retries reuse the
  same gap indices instead of re-invoking the LLM and getting a different
  gap set.
- **Application.** `PartialCloseouts::Reconcile.call(agent_run:,
  assessment:)` does the durable work — opens owners through the existing
  marker-based recovery path (idempotent across retries), records
  `IssueDependency` edges, rewrites the parent body to publish the
  dependency wording, and aggregates human prerequisites into one blocking
  Inbox notification under
  `PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE`. The legacy path
  reuses every replay-safety primitive the workflow uses; it does not
  introduce a parallel code path.
- **Sync-confirmed repair.** A dependency-body repair remains `pending_sync`
  until a GitHub synchronization observes the expected content digest. A
  confirmation is considered only when that GitHub fetch returned and synced
  its source issue; an omitted incremental response leaves it pending. A
  mismatch advances a bounded three-attempt counter; exhaustion records a
  retryable failure with a manual sync-review path and stops automatic
  confirmation.
- **No mass-mutation.** ReconcileLegacy does not touch `paid_state`, does
  not infer completion from closed children, and does not auto-close the
  umbrella. The umbrella remains open for its final audit; legacy
  reconciliation only restores the focused follow-up issues and the
  operator prerequisite notifications that the partial-closeout workflow
  would have produced on a fresh run. The `partial_closeout` Inbox lane
  continues to derive from evidence (`Issues::CloseoutEvidence`); the
  legacy sweep only fills in the recorded gaps and notifications.
- **Visibility.** The sweep is restartable; an interrupted pass leaves the
  `creating` markers in place, and the next pass resumes via the existing
  `Reconcile#create_owner!` recovery. The Inbox already exposes the lane
  (`OPERATOR-INBOX-002H`), so a successful sweep immediately surfaces the
  focus work and the blocking prerequisite for the operator without any new
  UI surface. The sweep itself is invokable through an authorized rake task
  (`bin/rake issues:reconcile_legacy_partial_closeouts ACCOUNT_ID=<id>
  BATCH_SIZE=<n> AFTER_ID=<cursor>`) that the operator console / MCP surface
  can call with the account scope; the task prints `next_cursor` and prompts
  a follow-up invocation when the batch filled. A daily GoodJob sweep invokes
  the same service for each active account and persists its account/run cursors
  in chained GoodJob arguments, so it resumes the next bounded window without
  an operator-paced loop. Its concurrency control reserves two queued positions
  while permitting one performer, so an overlapping cron enqueue cannot consume
  the cursor-carrying continuation's slot. Structured completion logs expose scanned,
  reconciled, awaiting-operator, retryable-failure, reassessment, skipped, lock,
  and cursor outcomes; each reconciled run continues to expose its assessment in the
  existing partial-closeout Inbox lane. An
  account-scoped advisory-lock contention returns a distinct result and the
  rake task and scheduled sweep preserve the cursor rather than presenting a
  zero-row sweep as a completed backlog.

### Automatic advancement after investigation (#4223)

After the shared reconciler persists a current assessment, `PartialCloseouts::Advance`
uses the existing scoped continuation authorization to schedule one fresh acceptance
audit when the assessment has no remaining gaps. This handles stale historical gap
reports whose implementation shipped after the previous audit without asking an
operator to bypass the merged-PR duplicate-work guard. Patched workflows invoke the
advance activity only after PR creation returns with the source run terminal;
`PartialCloseouts::Advance` also refuses a non-terminal source run. This preserves
the continuation admission guard against every other in-flight run on the issue.
Bounded legacy reconciliation already operates on terminal runs. The advancement path
records the normal continuation evidence and audit event, and is idempotent through
the existing open request and active-run constraints.

The source run can finish before its pull request merges. At that point the
merged-PR evidence required for continuation admission does not yet exist, so
an advance attempt may correctly report `not_stalled`. A bounded periodic
acceptance-audit sweep revisits open partial closeouts after merge. For active
auto-pick projects, it queues a report-only `analyze_issue` acceptance audit
when the current assessment is missing or stale and ordinary continuation
guards permit it. The audit's logical identity is the issue plus the
closeout-evidence source revision; every execution attempt under that identity
is one continuation request and run, so a fresh logical audit needs new
terminal evidence through ordinary admission. #4992 migrated transient-failure
recovery onto the shared retry mechanism
(`docs/intent/agent-run-retry-contract/`, AGENT-RETRY-016): when an attempt
fails transiently, `MarkAgentRunFailedActivity` schedules one delayed
`AcceptanceAuditRetryJob` (GoodJob concurrency-keyed per run) whose claim
(`PartialCloseouts::RetryAcceptanceAudit`, eligibility from
`AgentRuns::AcceptanceAuditRetryPolicy`) serializes on the issue lock,
rechecks that the attempt is still the current transient failure for an
unchanged digest, and re-runs the ordinary `Issues::RequestAcceptanceAudit`
path — so every auto-pick, trust, pause, dependency, budget, and
one-open-request guard stays authoritative — then marks the failed attempt
`retried` and records successor lineage in `external_metadata`
(`acceptance_audit_retry_attempt` / `acceptance_audit_retry_of_agent_run_id`).
The sweep converges on the same claim: while backoff is open it re-arms the
delayed job (the concurrency key discards the duplicate), and once backoff has
elapsed it claims directly, so sweep, delayed retry, and operator-requested
audits are idempotent — they can neither mint concurrent audits nor exceed
the budget.

`PartialCloseouts::AcceptanceAuditFailure` classifies a terminal attempt
before it counts against any budget: transient transport/infrastructure
unavailability (typed transport/timeout/invalid-JSON categories, a
Temporal activity timeout that ends the audit before it records a typed
failure, an exhausted runner pool, and legacy transport failure messages)
is the only retryable class; a substantive assessment — including one
reporting unmet criteria or incomplete input coverage — cancellation,
authentication/configuration failure, budget exhaustion, rate-limit
recovery, and any other deterministic failure never loops, and human
prerequisites remain admission blockers rather than retry cues. Attempts
are bounded by the project maximum, defaulting to five per source revision —
the evidence generation —
including operator-requested attempts and attempts made under an earlier
approved-intent revision, because an issue-body edit changes the approved
intent without changing the evidence; retries wait 30 minutes and then use
a capped 60-minute delay.
A higher extraction limit can make a previously impossible inventory feasible.
When the latest audit stopped before extraction and the recorded count still
matches the current scope, the sweep may request a fresh report under the
same evidence and intent revisions. The failed attempt remains counted.
The new request uses ordinary admission and preserves the original failure.
The same rule applies when the latest failed audit's attempt trace confirms
an out-of-memory kill and its admitted text memory limit now exceeds the
recorded limit. This covers a provider failure followed by a fallback setup
error. A signal alone or a failure at the current limit cannot reopen admission.
Once a capacity failure is resolved, a later transient failure can use its
ordinary retry path and backoff within the original allowance.
With attempts remaining, the Inbox identifies recovered memory or criterion
capacity and leaves admission to the normal guards. A spent allowance still
shows the stop reason and the attempt-limit action.
A changed approved intent may permit a further attempt against the same
source revision without resetting that revision's attempt budget. When
automatic retries stop, the Inbox detail pane shows the stop reason and
attempt count (`AutoAudit.retry_state`) with the supported operator
action: repair the named cause and request a fresh audit, or let new
terminal evidence earn a new bounded audit.
The existing auto-pick control governs this work;
there is no separate audit enablement toggle. The project attempt maximum
controls only the bounded execution allowance. The GitHub-sync repair leaves a gap-free,
audit-pending source issue out of manual review while its non-closing PR is
open. After merge it places the source issue in this lane rather than treating
its premerge source-closure disposition as final acceptance. Operator-requested
audits use the same durable request and count toward the attempt limit for that
generation.

The acceptance-audit sweep processes one project and one candidate issue per
job. The bound includes eligibility inputs, closeout diagnosis and acceptance
admission; preparing other candidates cannot delay the yield. Refusals,
non-stalled candidates and evaluation errors also yield through the existing
continuation. The cursor advances past that candidate while preserving the
captured project and issue end IDs and the count of admitted audits, with at
most three new audits per project per cycle. Candidates left after that limit
wait for the next scheduled sweep.

It only operates while `Issues::AutoPickProjectGate` is open and delegates all
remaining admission to `Issues::RequestContinuation` / `CloseoutStatus`; explicit
holds, trust, budgets, dependencies, scanner verification, and human prerequisites
therefore remain authoritative. Assessments with agent-owned gaps create or reuse
their focused owners and wait for those owners; human prerequisites remain Inbox
items with their exact requested evidence. No path here closes an issue, reopens a
closed owner, dismisses a scanner finding, or treats a merge as verification.

### Human closeout guidance (#4189)

The lane's recovery actions assume the operator already knows which action
fits. The pane therefore carries task-oriented decision guidance (five paths:
review the recorded criteria/evidence; continue agent-actionable work;
create/link prerequisite work; supply human evidence; close on GitHub only
after a current audit accepts every criterion) and links to an in-app operator guide
(`InboxController#partial_closeout_guide`) that explains, separately, what
completes a run, what clears an Inbox item, and how the evidence-gated GitHub
close action works — including that an open issue remains visible despite an
internal attestation and that a failed close retains the same retry path, and
that audit completion, gap transfer, and epic acceptance are distinct
outcomes (a follow-up owner is not completed acceptance evidence; an explicit
scope revision preserves ownership of the outstanding requirement).

The close action's rationale is editable: the pane collects a specific
completion rationale referencing evidence instead of posting a hidden canned
reason, and `Issues::ResolveCloseout` refuses the legacy canned sentence
structurally (no semantic approval heuristic). The successful action records
the actor and evidence-generation digest before the resulting GitHub closure
clears the item.

The continuation offer explains its authorization semantics: one run, other
holds still apply, and the reason should describe remaining work plus the
expected evidence (with short examples for fresh acceptance audits,
implementation gaps, scanner verification, and human-only evaluation). Human
prerequisites identify the requested evidence, who must supply it, how to
submit or link it, and what resumes automatically versus what requires a
deliberate continuation; agents are never retried for unavailable human
evidence.

Prerequisite linking is available from the pane (`link_prerequisite` on
`projects/agent_runs`): it appends `Depends on #N` wording to the stalled
issue via the project GitHub client and reuses `Issues::ParseDependencies` to
refresh local records immediately, showing the successful linkage and when a
full sync is still required — the same services the agent `create_issue` /
`edit_issue` tools use.

### Capability-aware technical prerequisite validation

An Inbox prerequisite that needs execution-environment evidence may offer a
bounded validation against a fresh, pinned `AgentRun`. Before it starts, the
action asks `Containers::BackendScheduler` for compatible execution hosts and
uses the existing runner/provisioner capability contract. It never treats the
control-plane browser or investigation workspace's Docker socket as evidence
about those hosts. The inspected host is persisted as the run's planned host,
so the container, its workspace volume, and its sidecars are created on the
daemon the capability decision approved instead of the local default.

The analyzer command is the reviewed recipe input, not an operator-provided
shell command. The attached marketplace tool is not a second recipe input: a
tool sidecar carries an image, a port, and its own environment, so the tool is
exercised by provisioning it through `Containers::McpProvisioner` and
publishing its endpoint to the analyzer. The validation provisions the normal
isolated environment, restores the pinned commit into the shallow clone
(the clone only carries the default-branch tip, so a commit pinned by an
earlier run is fetched before it is checked out), invokes the analyzer through
`execute_in_execution_environment`, records bounded stdout/stderr/exit status
plus pinned checkout, image, tool identity, sidecar endpoint, and cleanup
outcome, and then tears down both resources. Commands do not receive host
shell access or a Docker socket; existing image allowlists, network policy,
hardening profiles, and resource budgets remain authoritative.

For configured project services, validation uses the selected runner's normal
service provisioner before starting the execution container (#5219). This
reuses its private database per run and persisted service environment; it never
borrows the control-plane database. Evidence records service IDs and environment
key names, never credentials or URLs. Cleanup stops the execution environment
before releasing its service references and private database, including partial
setup, cancellation and a deleted run. Other running users and transient preview
references retain their shared services. No configured services means no service
startup or auto-detection during validation.

Each reviewed requirement carries a native execution limit, defaulting to 300
seconds and bounded to 1–900 seconds. Operators may review a larger finite
limit for a cold dependency installation and its check; ordinary pre-commit
execution and application LLM deadlines retain their existing policy. Manual
technical validations snapshot this value with their command. Staged mappings
bind nondefault limits into the reviewed target digest, preserving existing
default-limit digests, and reject a changed target before execution. Invalid
persisted limits fail before provisioning. Evidence records the applied limit;
performance comparisons also retain their independent total measurement budget.
The 900-second maximum leaves time within the 20-minute job deadline for checkout
and deterministic cleanup.

The validation run is report-only. It carries its own goal, so it never
inherits the implementation-admission gate of an implementation goal; a
stalled issue whose feature intent is not released can still collect evidence.
Native prerequisite validations and merged-revision closeout checks compete
through `ProcessRunQueueJob` with ordinary runs. They retain account fairness,
priority, pause/control, compatible-host, capacity and infrastructure-spend
policy. Synthetic preview operations and live-target read-only observations
remain outside this native dispatch path.

The scheduler reserves the admitted host on the same native run and durably
hands it to its existing execution job. It does not select an LLM runner or
start an agent Temporal workflow. Reservation and job persistence share a
transaction; failed handoff leaves the original run queued. A persisted
dispatch identity is consumed once before provisioning. Duplicate or legacy
job deliveries may wake the scheduler but cannot independently claim queued
native work. Delayed execution rechecks the original authorization and pause
policy, and cancellation or a terminal result cannot be overwritten. The
running reservation counts against shared capacity while the execution job
waits; `started_at` marks actual native execution rather than queue admission.
A dispatch that remains unstarted beyond the stale-claim threshold is rechecked
under the run lock and released through the existing deferral path. It retains
its inputs and execution allowance, consumes the existing bounded stale-requeue
budget, and wakes ordinary queue selection. Exhaustion leaves it terminal.
An executing dispatch or a run with provisioned resources is not unclaimed;
late deliveries cannot consume an expired dispatch identity.
The executor
reloads that lifecycle state around provisioning and before command execution,
so cancellation stops work at the next external-operation boundary; its ensure
path still removes any workspace, container, or sidecar already provisioned.

Missing prerequisites are terminal evidence, not a retry cue. No compatible
backend yields a backend setup action. A disabled `marketplace_tool_sidecars`
flag yields the exact scoped pilot-authorization action; it is never enabled
by the validation. Denied images and missing credentials similarly retain the
provisioner's explicit rejection. Results are `unavailable`, `failed`, or
`completed` and are stored on the synthetic run plus a bounded latest-record
projection on its originating run's reconciliation data. That projection is
included in the closeout assessment source revision and in the next bounded
assessment's evidence, so a terminal validation invalidates stale criteria
without treating the result itself as acceptance. A changed checkout, image,
tool snapshot, or scope requires a fresh validation.

When a validation record is present, the partial-closeout Inbox pane shows its
latest outcome and exact setup action. The operator can therefore resolve an
unavailable backend or rollout authorization before requesting a fresh
assessment and retrying, rather than inferring remediation from stale evidence.

The criterion-level closeout assessment identifies technical validation work
separately from implementation and human evidence. For each unmet or unknown
technical criterion, it may name one enabled, reviewed requirement whose
command tests that criterion and the exact attached tool when a sidecar is
needed. The Inbox presents that prepared command as a named action on
the criterion; it never asks the operator to choose from unrelated project
checks. If no matching recipe, pinned source run, or matching attached sidecar
is available, the criterion states the exact preparation step instead of
offering a misleading run action. A stale assessment requests a fresh audit
before offering an execution action. The server resolves the named requirement
against the actor's effective project configuration again at submission time.
Criterion-specific runs copy only the named tool sidecar and omit unrelated MCP
servers; native checks copy neither attachment type.
Validation evidence remains evidence for a later assessment, not an automatic
attestation that the criterion is satisfied.

Pending chat write-tool confirmations visibly distinguish proposed/awaiting
confirmation, queued, refused, and completed actions, link a completed action
to the run it created, and a conversational message sent while a confirmation
is pending persists a durable notice stating it is not an approval and
nothing has run yet — a conversational "yes" is never displayed or recorded
as an executed action.

### Acceptance assessment evidence (#4186)

Each semantic partial-closeout assessment persists criterion states and its
source-evidence and approved-intent revisions on the originating run. The Inbox
and authorized chat context read that record and compare its revisions with
current deterministic evidence; they never call an LLM during rendering. A
revision mismatch is visibly stale, and missing evidence remains unknown.
Each accepted assessment also persists a criterion inventory with stable
identities. A separate semantic request establishes the inventory from current
source intent before the completion verdict, without using native successes or
verdict states to choose its scope. A first or revised-intent verdict cannot establish
its own inventory. Both requests share the existing bounded assessment timeout.
Extraction and verdict validation each support up to 32 criteria. The separate
limit of ten gaps bounds follow-up work. A criterion can be assessed without
creating a new work item. A scope of more than 32 remains unresolved.
An empty inventory or source intent beyond the existing evidence bound cannot
authorize closure. For an unchanged intent revision, deterministic code gives a
fresh extraction the union of recorded inventories and distinct recorded
criteria across every assessment for that revision, and rejects an
extraction that omits or substitutes any of those criteria. Inventory reuse
also requires the complete recorded scope; an older complete inventory may
be reused, while disjoint incomplete inventories require a fresh extraction.
The final source-closing disposition independently checks historical coverage.
The read projection retains omitted same-intent obligations as unknown and
requests a fresh audit, preserving the original stored assessment and its
evidence. Historical scope reads project criterion identities rather than run
transcripts or evidence, and batch consumers can share one scope query.
The root-prerequisite ranking reads freshness metadata only, using batch
source revisions without materializing criterion projections or history.
A narrower current record permits normal bounded reassessment after a completed
audit, within the unchanged evidence-generation attempt allowance, and cannot
authorize closure by itself. The bounded rejection
diagnostic retains the omitted count and representative criterion labels, so
persisting the failure does not reduce its explanation to an Array type name.
Paid reports a scope-capacity diagnostic before any semantic request when
the combined scope exceeds the extraction bound. The verdict must contain
every current identity exactly once. This prevents
a successful scoped native check from erasing a release, adoption, human, or
external obligation. An intent revision creates a fresh inventory and retains
the older assessment as history. A legacy or provenance-mismatched inventory
stays visible but is not an accepted projection: it cannot authorize automatic
or owner closeout, and it asks the bounded audit path for a current inventory.
A record without any inventory keeps the existing refusal, because it carries
no scope to refresh from. An optimistic malformed report may still request the
existing bounded binding-repair audit when all required measured evidence is
ready; this does not make the old report eligible for closure.
An acceptance audit saves a newly validated inventory before requesting its
verdict. If the verdict fails, the inventory remains separate from the failure
diagnostic and any assessment. It contributes to the same-intent scope and
can seed the next attempt when all identities match the issue and the
inventory covers the recorded scope. A completed report supersedes the
checkpoint. An inventory alone supplies no verdict or closure authority.
The same validation governs checkpoint reuse and historical scope. Invalid
checkpoints contribute no identities. New reviewed keys absent from an old
inventory require extraction, with the union of required keys and recorded
scope checked against capacity first. Extracted text is bounded at 64 KiB
and identities must be distinct after whitespace trimming.
Current owner state is resolved from the project-scoped issue record, so a
closed child cannot silently satisfy an unmet criterion. The assessment also
records a classification (`awaiting_final_audit`, `blocked_implementation`,
`missing_measured_results`, or `coordination_epic`) and a supported next action
that explains when open ownership makes another run duplicate work. A fresh
semantic assessment remains a bounded explicit `agent_harness` operation.
An `awaiting_final_audit` classification is not completion evidence: until the
final audit establishes acceptance, its source issue remains dependency-blocking
even when its non-closing source PR is still open or draft.

### Report-only acceptance audits (#4595)

When an assessment is missing or stale, Inbox offers a distinct **Run
acceptance audit** action. It uses the existing scoped-continuation admission
transaction, but records `acceptance_audit` in the request evidence and queues
an `analyze_issue` run rather than a `create_pr` run. The workflow recognizes
that persisted mode and invokes a dedicated audit activity which refreshes the
criterion assessment on the run and passes that snapshot through the
deterministic partial-closeout reconciler before completing the audit. The
reconciler records any follow-up owner or operator prerequisite as durable
evidence; the audit still does not create a follow-up run, change the issue
state, create a pull request, or authorize implementation. The normal
request/run lifecycle remains the durable progress, cancellation, failure, and
retry surface. Audits use the selected runner and configured fallback runners,
with a per-runner limit and an overall deadline. A candidate that cannot serve
the request at all is skipped rather than failed, so an unavailable fallback
neither masks another runner's failure nor turns a retryable transport failure
into a permanent one. A permanent failure from any candidate — an expired
credential or a violated model policy — outranks an earlier transport failure,
so the audit reports the actionable cause instead of being retried as though
it were transient. The existing one-open-request
and active-run constraints
deduplicate audit requests for an evidence generation. Deduplication only
reuses an open request whose persisted mode and run goal match the requested
operation: a request that would authorize a different operation is refused with
the open authorization named, so an implementation continuation is never
reported as an acceptance audit and vice versa. All ordinary
continuation guards remain authoritative.

An explicit operator audit request that joins an existing automatic audit can
request its operator scheduling priority through `AgentRuns::PrioritizeAudit`.
The run keeps its trigger, admission evidence, policy signature and retry
identity. The queue-priority segment owns the timestamp, actor audit and
SQL/badge parity contract (QUEUE-TIER-007); automatic joins and already claimed
work keep their ordering. Scheduling intent grants no new execution or closure
authority, and the existing dequeue checks remain authoritative.

### Recovered bounded audit input (#6275)

A bounded audit input can be incomplete when it was assessed and complete
now, with no change to the evidence. The packet recipe decides how much of a
merged PR description reaches the assessor, while the source revision binds
the full description. A source whose merged PR description was truncated by
the former limit therefore keeps an incomplete assessment whose source and
approved-intent revisions still match the current evidence, so neither the
operator request path nor the automatic sweep could reach another audit for
it: the recorded assessment was neither stale nor complete.

Paid recognizes that recovery from the current packet's own coverage. The
recorded assessment must name an incomplete input, describe the same source
and approved-intent revisions that exist now, and the packet built now must
deliver every component completely for those same evidence identities. Legacy
reason-only records recover the affected merged PR identities from the same
tenant-bound evidence under the former description limit. Recovery is an
input fact: it earns one report-only assessment through the ordinary request
and sweep paths, and never satisfies a criterion, closes the issue, resolves
a human prerequisite, renews a spent native allowance, or authorizes
implementation.

One recovered packet earns one assessment. The admission records the
recovered input — its source and intent revisions, the incomplete reasons it
replaced, and the recovered merged PR identities — on the continuation
request, so a second request for the same packet is refused with a named
reason, and a bounded retry continues that same chain instead of opening a
second one. The source generation's existing attempt budget still bounds the
spend: a recovered input spends the attempts already consumed by its
evidence generation rather than opening a new one, and an exhausted budget
keeps a concrete honest stop. Open-request deduplication and the issue lock
continue to collapse an operator request and a concurrent sweep onto one
request and one run.

Unchanged incomplete input, a drifted source or intent, an incomplete
residual component, and an already-complete assessment are not recoveries:
they keep the ordinary stale-or-current answer. A drifted source is a
different assessment and takes the ordinary fresh-audit path; it is never
reported as a recovery.

### Pre-start authorization deferrals

A system cancellation before an acceptance audit starts records a typed
authorization-deferral marker with the cancellation. Phase cancellations of
non-audit work need no closeout-recovery metadata. Dequeue requires the
captured delegation signature to match before executing an old request.
Recovery instead checks current authority for a fresh request: restored or
newly selected delegation can authorize a new audit with its current signature
while the old execution stays cancelled. Without current delegation, a
previously delegated request remains withdrawn; a nondelegated request uses
the current Issue preparation policy. A disabled phase is reported as that
phase blocker, not as withdrawn closure authority.

A fresh audit passes ordinary admission under the issue lock, retaining the
old cancelled run and consumed request. Every attempt still counts against
the existing source-generation budget, and the one-open-request and active-run
constraints remain in force. For pre-marker history, only an automatic,
never-started acceptance audit with the exact historical system-generated
phase-disabled cancellation value qualifies for the same bounded recovery.
Other unmarked cancellations and all cancellations after execution started
remain terminal for that generation. Cancellation metadata is merged with the
current persisted metadata under the run lock, preserving unrelated keys. Recovery never
turns scheduling priority into authority, starts replacement coding, or
accepts the issue.

### Stale prerequisite-audit recovery (#5057)

An active partial-closeout notification continues to block implementation,
ordinary dequeue, and GitHub closure. When the notification is a human-only
prerequisite on the same stalled closeout and its assessment is missing or
stale, an authorized report-only acceptance audit may pass that one guard at
request time and dequeue time. The exception is revision-bound to the audit's
persisted source and intent revisions, and the existing open-request and
active-run uniqueness constraints still deduplicate it. Dependencies, external
prerequisites, tenant scope, trust, budget, pauses, and every other admission
guard remain authoritative. A human decision, an external prerequisite, or
unchanged current evidence therefore remains a named refusal with its normal
recovery route. The audit neither resolves the notification nor treats
environment availability as criterion evidence; its fresh assessment must
surface a reviewed criterion-specific technical validation, setup or
authorization requirement, or a genuine human decision.

### Held-delivery reconciliation (#4614)

A merged delivery record may coexist with `manual_review`, including a
reopened issue or an enhancement/parser/transport stop. That hold is a human
decision boundary and is never cleared, but it must not erase the bounded
technical recovery path. The legacy reconciler therefore assesses an otherwise
eligible merged-delivery run behind manual review once and reuses
`PartialCloseouts::Reconcile` to record focused existing/new owners or a
specific human prerequisite. It leaves `paid_state`, `manual_review_reason`,
labels, rollout settings, closure, and ordinary dequeue eligibility unchanged.
The resulting terminal reconciliation status prevents no-change reassessment;
the existing manual-review Inbox entry remains the operator's action surface.

This is bookkeeping under the reconciler's existing project-scoped authority,
not closure or product-decision delegation. `needs_input`, pauses, untrusted
issues, non-open issues, and pull requests remain excluded. The assessment
continues to bind its criterion evidence to the current closeout digest and
issue-intent revision; a later explicit acceptance audit is required when
those revisions change.

### Root prerequisite leverage ranking

The selected partial-closeout detail provides a read-only, bounded ranking of
open root prerequisites by the distinct current partial-closeout queue issues
reachable through the persisted effective dependency graph. The ranking uses
the same local dependency, blocking-state, and auto-pick eligibility contracts
as scheduling; it does not synchronise GitHub, call an LLM, alter priorities,
or mutate dependency links while rendering.

Each entry separates direct from transitive reach, deduplicates shared
downstream work, and exposes one concrete root-to-blocked-issue path. A path
labels the root as necessary and separately states whether completing that root
alone would make the downstream issue runnable; independent blockers remain
visible rather than being implied away. Current closeout-assessment freshness
is shown on each path, and stale assessment never establishes acceptance.

Traversal is account-scoped, limited to visible current lane membership, and
bounded by node, ranked-row, and path limits. Recursive rounds bind each
discovered frontier node to the existing `issue_dependencies(issue_id,
depends_on_issue_id)` lookup rather than materializing the account-wide
blocking-edge relation before traversal. This bounds database work to the
bounded discovered graph while retaining the local, resolved-external,
deployment, tenant, and blocking-state predicates. Graph issue rows join projects for
account filtering but preload shared project records separately, so project
audit history is not repeated for every graph node. Canonical auto-pick admission is
evaluated only for roots in the bounded ranked result, so projects whose roots
cannot be displayed do not add admission work to an Inbox render. Persisted
cycles, unresolved external edges, and human-decision prerequisites are
explicitly excluded from the rank with a diagnostic count, so they cannot be
mistaken for actionable roots.

## Alternatives considered

| Decision | Alternative | Rationale |
| --- | --- | --- |
| Project-configured audit maximum, default five | Fixed global maximum | Projects can bound recovery spend according to their operating needs. |
| Preserve evidence-generation attempt history when the limit changes | Reset the counter on settings or intent changes | Counter resets multiply authorized execution without recording its prior spend. |
| Re-evaluate exhausted transient failures through ordinary admission | Immediately enqueue every exhausted audit after a settings edit | Ordinary admission preserves backoff, capacity, deduplication, and current authority. |

- *Generic picker over project checks*: rejected because a check being enabled
  does not establish that it proves this issue's criterion. The semantic
  assessment selects a matching reviewed recipe; execution validates that it
  remains enabled and that the assessment is current.

- *Lift the merged-PR guard via paid_state*: explicitly rejected — the guard is
  deliberately state-independent (#3432/#3588 review follow-up).
- *Blanket "clear blocker" action*: rejected by the issue; recovery actions are
  scoped (one continuation per request against one evidence generation).
- *Persisted inbox items*: the lane derives from evidence columns like
  `retry_limited` does; only the scoped authorization and the resolution
  dismissal are persisted.
- *Per-project cache of the stalled-closeout result (#4558)*: rejected — the
  `inbox` cache version is a badge boundary rather than an admission-input
  boundary, so the lane list would inherit the badge's staleness.
- *Persisted stall read model (#4558)*: accepted in RDR-081 and enabled per
  project by #4912's default-off rollout guard; it supersedes only the
  live-evaluation part of the derived-lane decision, never the admission
  authority.

## Open Questions & Future Decisions

### Resolved

1. ✅ The lane's admission authority is `DefaultCandidateSource.eligible_scope`
   at evaluation time; the lane reports admission, it does not decide it.
2. ✅ The lane's membership stays derived from evidence, not persisted as Inbox
   items.
3. ✅ The owner chose Option B, the persisted stall read model in RDR-081, for
   the lane's request-path cost (#4558); #4912 implements the guarded read path
   and recomputation contract.

## Report-only audit through a stale prerequisite

A prerequisite notification protects implementation and closure until its
criterion is evidenced. It does not prevent a report-only audit of a stale
assessment for the same source issue: that audit is the bounded way to decide
whether the prerequisite is still applicable. Audit admission lifts only that
notification guard, rechecks all other eligibility conditions at request and
dequeue, and leaves the notification in place until assessment reconciliation
records sufficient evidence. Current assessments and unchanged retry
generations do not create another audit. A notification that also records
unresolved external prerequisites keeps its gate until those states clear.

### Stalled candidate evidence query

The stalled-closeout SQL prefilter first limits run-recorded evidence to each
source issue, then applies the existing project, goal and canonical PR URL
conditions. An OFFSET 0 optimization boundary prevents PostgreSQL from replacing
this narrow issue lookup with repeated intersections of a broad project/goal
index. Tenant policies remain active inside the source lookup. This avoids
loading historical merged evidence across all projects for a small open-issue
candidate set. Parent-linked and no-code evidence and admission exclusions stay
unchanged for one project and project lists.

## Private local snapshot validation

An authorized project operator may submit a bounded content-addressed unified
patch against an immutable parent revision for technical-prerequisite QA. The
project agent-runs boundary admits the submission and persists the parent,
patch digest and bytes, reviewed command,
criterion, tested paths, actor, and any selected prepared-image identity on a
synthetic native validation run. Admission resolves the submitted parent
revision through the project's repository credential, so a well-formed SHA
that does not exist in this project's repository is rejected before a run is
created; execution still fetches and rechecks the pinned commit itself. It
uses the same `ProcessRunQueueJob` admission
and native execution job as all other technical validations; capacity deferral
therefore retains the same queued run rather than introducing polling or a
second executor.

The control plane accepts only UTF-8 patches with safe repository-relative
paths, rejects traversals, secret-bearing paths, links, unsafe modes and binary
changes, and rechecks the content digest after checkout. Admission also
verifies each hunk body against its declared line counts, counting bare empty
lines as context the way `git apply` does, and rejects an overrunning or
truncated body and a hunk header inside an incomplete body; such divergence
would let a hunk swallow the file headers of a trailing traditional entry and
hide its path from the safe-path checks, so the recorded tested paths stay
equal to the set git would apply. The execution container clones the recorded
parent before applying the patch, so host source, index, and unrelated edits
are never read or changed. Selected prepared images
must be registered for the same project and account, have a successful immutable
build whose exact dependency-manifest inputs match the submitted parent, and
have those inputs unchanged by the patch. Missing capability fails as a technical
prerequisite; it neither rebuilds nor substitutes an image. Snapshot success is
private test evidence only and cannot close or merge the source issue or claim
operating adoption.

## Owner-withdrawn requirements

An authenticated owner may explicitly withdraw a prerequisite when changing
current intent. Record the decision, actor, reason and withdrawn occurrence;
preserve the original criterion and evidence history. The resolved notification
uses `owner_requirement_withdrawn` to release its scheduling guard and recheck
normal eligibility. Generic dismissal or resolution does not grant this release.
Withdrawal does not satisfy a criterion, close an issue, renew an allowance or
waive another occurrence. Human reference evaluation is optional feedback and
must not become a mandatory dependency of autonomous factory work.

Withdrawal is an owner-authorized, audited operation on a named current
occurrence and expected issue intent revision. Lock the issue before its
notification, matching reconciliation lock order. Archive only the withdrawn
occurrence; a mixed notification remains held for its other occurrences. The
last withdrawal binds its release to the audit event and exact remaining
occurrence set. An unaudited marker is invalid. Upgrading a generic resolved
notification to an authorized withdrawal must also recheck eligibility.

The Inbox partial-closeout detail offers the withdrawal next to the evidence
submission for each occurrence, visible only to the project's effective owner
with project update authority. The form carries the notification, the named
occurrence, the current intent revision at render time and the owner's reason;
the revision binding keeps the decision attached to the intent the owner
reviewed. The action posts to a project-scoped owner-authorized route that
invokes the withdrawal command; argument failures return to the entry with the
reason, and authorization failures keep the generic not-authorized response.

### Delegated design delivery

One-time design approval in the auto-merge segment may delegate follow-through
for a single explicitly identified design issue. After authoritative merge
observation, revision-pinned shared delivery evidence enters the normal
report-only acceptance path even when the PR lacks a closing keyword, and
equally when sync has already recorded the closing keyword's closure before
the worker attached that evidence: the association is admitted for the
already-closed target. Without a current accepted audit, delivery reports
`externally_closed` without recording verified completion. The report-only
audit and guarded closeout remain the acceptance authority.
The reviewed criterion inventory is a lower bound on audit scope, never a way
to omit other issue obligations. Only a current, cited assessment of the delivered
revision can authorize guarded GitHub closure. Partial, ambiguous and remaining
implementation obligations stay open and visible. Revocation, changed intent,
lost actor permission or a changed delivered revision refuses closure. Retries
use existing closeout leases and provider-state reconciliation; normal closure
callbacks and dependent admission remain the only release path.
