# LLD: Staged Closeout Adoption

```yaml
parent: partial-closeout-recovery
prefix: STAGED-CLOSEOUT-ADOPTION
```

## Problem

Staged closeout verification needs an explicit project decision before a later
scheduler can run any check. Neither merge automation nor phase settings is
that decision, and untrusted issue, PR, or agent content cannot make it.

## Design

Each project has one default-off enrollment. An authorized project maintainer
may enable or disable it. Disabling it immediately makes every mapping
ineligible without deleting its history.

Enrollments, mappings, and their source issues are tenant-owned records. When a
project or its account is deleted, mappings are removed before their referenced
parents and reviewers so the ordinary owner lifecycle can remove the complete
adoption graph. Deleting a measurement first nullifies optional run links, retaining run history without blocking issue or project deletion.

A reviewed mapping is an append-only revision for one source issue and stable
criterion string. It pins its stage, target shape, existing execution-path
key, version and digest, optional environment class, freshness, retry policy,
reviewer, review time, and bounded evidence policy. A policy may make an
immutable merged-revision technical claim version-bound: the source revision,
reviewed criterion, recipe version and digest, environment identity, and
retained receipt integrity must all still match, but elapsed wall time alone
does not invalidate it. Approval requires a recorded environment identity.
Native terminal persistence retains a canonical digest beside the receipt;
missing or changed receipt integrity prevents version-bound currentness. A
terminal envelope without a retained native result and numeric exit status is
not a version-bound artifact. This
checksum detects changes to retained content, not an independent provider
attestation. Version-bound claims also require a trusted immutable-input record:
the actual runtime image, toolchain/dependency manifest, verified native
capability, source/run/mapping lineage, and tenant/project-owned build provenance.
The existing prepared dependency manifest/verifier supplies that protocol;
an environment label or a self-consistent checksum alone cannot supply it.
The verifier explicitly records tool identities, endpoints and container IDs,
plus MCP declaration identities and actual MCP sidecar IDs. MCP declaration
records exclude command arguments, URLs and environment values; they establish
that auxiliary inputs exist without retaining credentials. Nonempty MCP
declarations or sidecars require a separate verified input contract and remain
unavailable for version-bound evidence under this protocol.
Its empty arrays/hashes represent absence of auxiliary inputs. Terminal
capture and later projection require all five typed empty collections;
missing fields, malformed scalars and unrecorded nonempty inputs remain
unavailable, including old records without explicit MCP input fields. Existing
receipts are not rewritten. A cross-boundary test follows the real producer through terminal
capture, cleanup and aged projection; isolated Docker/Git adapter responses
do not establish operating execution or acceptance.
Missing inputs, changed manifest/image identity, revoked provenance, or another
project's build leave the claim unavailable. Projection revalidates retained
provenance without running a container or provider call. Required service,
browser, tool, or other mutable inputs must also be recorded and verified;
an unsupported input remains unavailable rather than becoming an implicit
immutable input. This is not authorization to activate a prepared environment.
Current project service requirements and enabled MCP definitions are re-read
outside the query cache at terminal capture and evidence projection. Adding
an unsupported auxiliary requirement invalidates an earlier auxiliary-free
observation without rewriting its receipt. Disabled MCP definitions and other
projects do not alter that claim. Batch projections share two identity-only
configuration queries across all retained observations; records without
prepared provenance do not need those queries. Removing the requirement can
restore currentness when the recorded and current inputs match again; it does
not renew an expired live observation or restore any spent allowance.
Live observations remain time-bound. A policy may also
separately bound successful-observation renewals and failed-check attempts;
failed renewals consume only the failed-check allowance. Existing mappings
retain their original combined attempt allowance until an authorized reviewer
records a policy-only amendment. The amendment retains the mapping revision,
all receipts, spent generations and failure counts; it revalidates the mapping's
criterion and target. A separate read-only preview reports eligibility and
remaining allowance and the historical admission identity it counted before anything is recorded. A policy-only amendment does
not invalidate otherwise usable evidence: receipt-binding checks follow the
mapping as reviewed, not its amendments. Under a time-bound renewal policy, a
changed recorded receipt digest makes evidence stale, while a receipt without
a recorded digest or native result (such as a setup failure) stays usable and
only cannot be renewed. Missing receipt integrity prevents only version-bound
currentness.
New repeatable-check review proposes two failed-check attempts (the initial
attempt and one retry), one successful-evidence renewal, and the reviewed
typed transient categories. An explicit stricter choice remains unchanged.
Failure recovery is reviewed separately from successful renewal. Its bounded
retryable-outcome list admits only
typed setup, unavailable-environment, timeout or read-only-measurement failures.
A nonzero native command result requires diagnosis rather than semantic
classification from its text or exit code. A recorded setup action requires
responsible repair and verified release before further work; remaining budget
alone does not release that stop. Version-bound and explicitly declared
failure-recovery policies use the separate counters even without renewals.
Legacy policies with only a total attempt limit keep their existing behavior.
Native admission may release a reviewed setup retry only after the existing
capability inspector confirms current readiness. It records that observation
on the new generation, preserves the failed receipt, and still uses ordinary
queue/capacity/authority gates. The policy/progress projection itself performs
no backend probe. A trusted pre-provision failure with no container/worktree
needs no invented cleanup verdict; unknown or actually owned resources remain
blocked until cleanup is verified.
The existing three-generation admission ceiling remains required: separate
failure and renewal allowances must fit within it, and a policy exceeding
that capacity is rejected. Terminal timeouts count as failed checks. Unknown
native cleanup prevents renewal. Trusted read-only measurements have no native
container cleanup; their recorded terminal measurement-attempt binding is
required instead, and an explicit cleanup failure still prevents renewal.
Only elapsed freshness can renew a successful observation: missing, mutated,
truncated or otherwise stale bindings stop renewal with responsible repair;
renewal is not a way to repair provenance by silently replacing evidence.
New separate-policy native receipts retain and revalidate their terminal
checksum, while legacy mapping revisions keep their original behavior.
A partial receipt history cannot erase a
persisted generation. This change grants no renewal to an existing mapping.
An authorized reviewer may explicitly replace several mappings for one issue
in a single atomic review. Each proposed criterion, recipe, policy and scope
is validated against the actual current assessment before any old mapping is
retired. The project lock covers validation and persistence. The batch rejects
duplicate criteria, and any invalid entry rolls the entire review back. This
does not cache or fabricate assessment currentness: the resulting evidence
change may make the old report stale, and subsequent work requires normal
reassessment. Existing receipts and consumed attempts are never modified.
The authenticated mapping POST accepts either the existing single `mapping`
or an explicit `mappings` array, preserving the same project authorization.
Before rolling software back to a version that does not enforce the reviewed
policy, an authorized operator disables acceptance enrollment for affected
projects and waits for claimed work and cleanup to reach terminal states.
Queued checks revalidate enrollment before native execution; new renewals
cannot be admitted while it is withdrawn. History and reviewed allowances
remain intact. Native and live observation admission/claim boundaries read
the current persisted enrollment even when the caller retains an older
project association from before another request's withdrawal.
Enrollment must stay disabled on incompatible code; restoring
compatible, qualified code may restore the existing enrollment without
resetting attempts, mapping revisions or receipts. This procedure does not
authorize a runtime change or cancel work by itself.
Replacing or revoking a mapping retires the old
revision; future admission must select only the latest approved, current
revision. Review never creates a run. After an authoritative source-PR merge
observation, closeout verification admission selects each current
`merged_revision` mapping and creates one synthetic, queued
`closeout_verification` AgentRun. The run binds the project, source issue,
mapping/criterion, source PR number, observed merge SHA, and pinned recipe
version and digest. A database identity makes webhook replay, concurrent
observers, and Paid auto-merge/webhook overlap converge.

The goal is non-triggerable and excluded from the ordinary agent queue;
execution belongs to its dedicated successor work. Admission rechecks mapping
eligibility and automatic phase authority, rejects paused or inactive project
authority, and returns a stable, inspectable no-run reason. Completed evidence
with the same identity is current and is not replaced. The admission row and
its execution job persist atomically, so an enqueue failure leaves no stranded
queued identity against later observation. A bounded sweep retries
persisted merged PR observations after a disabled enrollment is re-enabled or
a webhook was missed. `live_environment` mappings do not qualify from a merge:
they wait for a separately confirmed live target. A changed trusted environment
signal admits one synthetic run per current reviewed criterion, check version,
environment class, and signal revision; duplicate delivery and a five-minute bounded signal-observation
sweep converge on that identity. Project and mapping cursors bound each job,
so a project with many reviewed checks cannot monopolize a sweep. The live run rechecks the signal immediately
before using the existing allowlisted read-only measurement, attaches that
attempt and its bounded result to the run, and submits current terminal
evidence to the existing report-only audit path. A successful read is evidence,
not an automatic criterion or issue pass; missing, stale, failed, unavailable,
or cross-tenant signals remain inspectable unknown or failure evidence.

Live-target claim and completion preserve the same authority boundary as merged
verification. Only an admitted synthetic closeout-verification goal may enter
the live execution path: inactive or paused authority, hard-stop budget, revoked policy,
changed mapping/check, or an environment class different from the running
environment cannot start a read. Completion rechecks the confirmed signal and
retains a scoped measurement-attempt link and immutable result/timing snapshot.
A read that finishes after its signal changes remains stale history. New target observations may reuse the approved criteria while their full intent revision is unchanged, even when earlier measurement evidence made the previous assessment stale; changed intent still requires a current review. A
measurement's successful execution is recorded as `observed`, without deciding
that its measured value satisfies the criterion.

The primary closeout audit packet projects these live receipts without
requiring a merged PR. It binds the run, current reviewed mapping, signal
revision, actual environment class, and matching tenant/issue/check/criterion
measurement attempt. Missing or mutated attempt linkage, changed signal,
changed intent/check, and the reviewed completion deadline invalidate current
evidence and its source revision. Measured values and diagnostics are bounded;
truncation makes coverage incomplete. Failed reads remain visible as failed
evidence, and an observed read never becomes a whole-issue pass.

The dedicated closeout-verification worker claims only an admitted queued run.
Immediately before execution it rechecks the persisted mapping against the
source issue, recorded merged revision, reviewed recipe version and digest,
automatic Release & Deployment policy, pause state, and budget. It resolves no
command from issue or PR content: the existing `TechnicalPrerequisites::ValidateExecution`
path receives only the currently matching reviewed recipe and performs the
pinned checkout inside its isolated container. A pause, hard-stop budget, or
stale assessment defers the queued identity for re-observation; an unexpected
exception before isolated execution begins also leaves it queued so transient
infrastructure failure cannot consume the identity. Pinned-target divergence, revoked policy, mapping or
recipe mismatch remain terminal stale outcomes. The terminal run retains a
bounded closeout evidence envelope with the source/criterion/PR/revision,
recipe and environment identity, command result, artifacts, timing, and a
distinct pass, fail, unavailable, cancelled, stale, timeout, setup, or cleanup
outcome. Capture the provisioned container identity and host before checkout or cleanup can clear them. Build the closeout receipt from the persisted technical record after cleanup so it retains that identity and the final cleanup verdict. Cancellation uses the same final persisted technical record, including when execution raises after cancellation. If the run row disappears during execution, identity refresh must not skip resource cleanup from the in-memory handle; that cleanup does not attempt run-bound ledger or evidence writes. Container system and command-output logs must also tolerate a missing or concurrently deleted run; a log association write must not interrupt execution or resource teardown. A terminal identity is never executed again.

For projects with an adoption record, an incremental issue payload reporting a closed PR resolves its authoritative
PR detail before committing that closure. A confirmed merge records the merge
revision and invokes the same admission path as a webhook or Paid merge.
Unavailable PR detail leaves the sync watermark unchanged for retry; closure
without a confirmed merge cannot create verification work.

Review requires a current closeout assessment. Admission for an observed merge
may reuse that reviewed criterion when the assessment's intent revision still
matches the issue, even though the merge has made its delivery evidence stale.
Changed intent, removed criteria, revoked mappings and changed checks remain
blocking. Scheduling a check never refreshes the acceptance assessment or
changes a criterion's verdict; fresh acceptance evidence is still required for
closure.

Mapping admission validates the criterion against the current persisted
closeout assessment, project/account scope, stage-to-phase pairing, and the
existing permitted registry. Historical criteria synthesized as unknown for display
do not authorize approval or execution: the latest persisted report must
actually assess the exact criterion key. Omission safety still retains those
historical identities for the next complete audit. Checkout validations resolve an enabled effective
`PreCommitRequirement`; live observations resolve only
`TrustedMeasurements::ALLOWLIST`. The stored immutable digest is recomputed at
admission, so a changed recipe/check makes the mapping ineligible.

An enabled recipe may opt out of ordinary pre-commit execution while remaining
available for reviewed postmerge acceptance. Such a recipe cannot back a
`pre_merge` mapping: approval and current-target checks require that pre-merge
recipes still run before commits. Mapping approval remains separate from recipe
registration and never starts execution.

The project closeout adoption surface and its JSON representation use the same
service and `ProjectPolicy#update?` authorization as any API/agent caller.
Project settings link to an HTML review page for enrollment, criterion/check
selection, replacement, revocation, and history. The page selects only current
assessed criteria and existing permitted recipes or trusted checks; it never
accepts an executable command. Each mapping exposes its reviewer, review time,
bound inputs and eligibility reason. Reviewed inputs cannot be edited in place,
and admission rejects a mapping belonging to another issue or project.

The curated Fully Automatic profile (`solo_automated`) carries the enrollment
as an explicit operating-mode target through the shared
`Configuration::Profiles::Settings` descriptor registry. Applying or
reapplying the profile stages the enrollment change through the normal
planner/applier authorization and audit trail; persistence keeps the
enrollment's reviewer identity and revision history, and serializes first
enrollment creation with the project row so concurrent applies converge on one
enrollment. Every other curated
profile explicitly pins the target off. The profile target controls
eligibility only: it never approves arbitrary commands, invents criterion
mappings, enables a deployment executor, or overrides phase policy — absent an
approved mapping or available target the project keeps an inspectable waiting
reason.

The legacy `ConfigurationProfiles` compatibility facade preserves its
actor-optional contract by authorizing this enrollment target before it stages
the target. If the caller lacks `ProjectPolicy#update?`, the facade reports the
enrollment change as skipped and applies every other profile target.

## Decisions & Alternatives

| Decision | Rationale | Alternative rejected |
| --- | --- | --- |
| Revision rows instead of in-place edits | Keeps the reviewed decision and invalidation history inspectable. | Editing the current mapping would erase the approval it superseded. |
| Registry references only | Prevents this feature from becoming a command or deployment executor. | Accepting arbitrary commands or targets would bypass existing authorization. |
| Merge identity stored on the source PR and run | Lets a bounded sweep recover missed delivery without treating merge as deployment, while preserving exact evidence provenance. | Re-fetching GitHub for every sweep would make recovery depend on a live provider read and obscure the observed target. |
| Explicit profile target for Fully Automatic | Enrollment flows through the reviewed planner/applier with the same per-level authorization and rollback as every other posture lever. | Deriving enrollment silently from merge/release settings would hide the adoption decision. |
| Separate renewal and failure budgets | A successful observation awaiting report-only assessment is not a failed check, while both paths remain finite and reviewed. | Reusing one generation count would exhaust renewal after success or hide failed reruns. |

### Required-stage closure boundary

A semantic all-satisfied assessment is necessary but does not override a declared
reviewed postmerge or live check. Before either explicit or delegated GitHub
closure, the shared closeout resolver verifies that each latest reviewed mapping
for a current assessed criterion has complete, current, successful matching
execution evidence. Revoked mappings, missing receipts, changed targets, expired
results, failed checks and incomplete evidence keep the issue open with an
inspectable criterion and next action. The same check is repeated immediately
before external mutation and during local reconciliation. A successful native
recipe or observed measurement remains evidence; it does not manufacture a
semantic verdict or delegate closure authority. Unmapped legacy criteria retain
the existing acceptance and policy gates.

The same readiness predicate augments the shared source-reference disposition:
an unverified required stage remains Tracks before merge even when a current
semantic assessment is optimistic. The existing PR-head, verification-revision
and citation comparisons remain unchanged. No merged PR body is rewritten.

An audit cannot erase a reviewed requirement merely by omitting its criterion:
a latest mapping bound to unchanged full issue intent remains required. If
approved intent changes and the current assessment no longer contains that
criterion, its historical mapping does not impose an obsolete requirement.

### Existing closeout progress

Reviewed required-stage criterion keys are immutable identities in acceptance
reports. The analyzer supplies those keys explicitly and requires exactly one
assessment for each, without paraphrasing or inferring semantic equivalence.
Missing, renamed or duplicate required keys fail the existing bounded response
contract before persistence. Unmapped criteria retain ordinary semantic review.

A current all-satisfied historical report whose required keys are missing may
obtain a normal report-only repair audit when all required verification remains
current, complete and successful. Prior reports and admissions remain intact;
the existing automatic per-source attempt budget counts the malformed completion.
Valid unmet or unknown verdicts do not qualify, and repair never grants closure
or implementation authority.

The Inbox's detail-scoped progress projection also presents required-stage
verification, semantic acceptance audit and factual source-issue closure as
separate milestones. Verification exposes its reviewed criterion, queued or
running state, target revision/environment, terminal outcome and freshness.
Waiting work names its next supported action; evidence collection never stands
in for the semantic verdict. The same structured projection is available to
Inbox chat. Reads do not enqueue work or create operator notifications; ordinary
queued/running verification remains outside human Action Required.

The existing Acceptance checks page accepts a project-scoped source selection,
including a previously closed mapped issue, so ongoing checks can be inspected
without adding a human Inbox item. Its selected-issue JSON and bearer-token API
return the same progress facts. Source selections cannot read another project's
issue. The enrollment summary names the actual wait or admitted run state
instead of reporting an implemented scheduler as missing.

### Bounded verification retries

A reviewed retry policy permits one to three total execution attempts for an
admission identity; absent policy means one attempt. A failed or expired result
may admit a fresh generation after at least one minute, subject to the same
current target, mapping, enrollment, phase, pause and budget guards. Cancellation
never automatically retries the same identity. Each generation has its own run
and immutable terminal receipt; webhook replay cannot execute or renew an old
receipt. A bounded periodic retry sweep recovers missed retry observations. It
reconciles each observed run's mapping identity rather than re-admitting every
mapping of its source PR once per candidate. A queued live-target identity has
at most one unfinished delivery; a finished or lost delivery may be replaced
without creating a generation or changing its attempt allowance.
Waiting, claimed and performing deliveries count toward the same unfinished
limit, including both advisory and persisted process ownership. A concurrent
sweep cannot append a waiting delivery behind a currently performing one.
Native queued identities continue through the shared queue wake-up and claim path.
Closed source issues cannot admit checks, retries or automatic acceptance audits.
An explicit source-issue pause also blocks new admissions and defers queued
verification claims without collecting evidence or consuming the attempt. The
same identity can resume after unpausing, subject to all current claim guards.

A complete, current terminal staged observation may exempt only a report-only
acceptance audit from the ordinary recent-PR synchronization grace. Plain
coding and continuation keep that guard, and every other admission, prerequisite,
authority and budget check remains active. This avoids consuming the reviewed
evidence lifetime while waiting for a grace period intended for implementation.
An audit queued before a newer observation may still report current facts, but
its earlier admission cannot authorize closure of the newer evidence generation.
The original request and report remain immutable; the same unchanged intent and
closure-policy signature may request a fresh normal audit for that new source
revision, retaining the existing per-source audit retry limit. Revoked policy or
changed intent cannot use this refresh path.

## Native execution capacity

A queued verification is not a hardware reservation. Its native claim must use
the ordinary scheduler advisory lock and shared run admission before changing
the existing AgentRun to running. Claim clears the default container host and
records the planned host and provisioning start, so shared host and rate limits
include the reservation before provisioning. The admitted host remains pinned
through execution. A denied or busy claim stays queued with a bounded factual reason;
the periodic retry sweep reobserves queued identities without creating another
attempt or renewing its allowance. Read-only live measurements do not provision
an agent container and keep their existing collection guards.
