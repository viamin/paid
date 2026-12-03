# RDR-084: Defer operating adoption from reviewed source integration

## Metadata

- Status: Proposed
- Owner decision: Required before acceptance or implementation.
- Prior RDR impact: Narrows no existing source-merge gate. It adds a proposed
  operating boundary to the development-environment update design.
- Related issues and explicit dependencies: #5374. Depends on #5293, #5326,
  #5306, and #5358 for supported worker adoption, quiescence, boot identity,
  and isolated SDK build evidence.

## Problem

The current post-merge path couples a reviewed self-repository pull request to
an attempt to update the running development environment. A merge can therefore
start checkout, dependency, migration, and worker lifecycle work despite those
operations lacking safe task quiescence or compatibility evidence. The same
coupling blocks otherwise source-ready pull requests behind an operating
prerequisite.

## Recommendation and serious alternatives

Adopt a default-off deferred-adoption policy. A qualifying source merge records
a durable, revision-pinned request and source lineage, but it does not start an
operating update. An authorized reconciliation later performs the existing
operating work only after compatibility and task-safe quiescence rechecks.

Retaining the present pre-merge operating requirement is a serious alternative.
It avoids a new durable state machine, but keeps independent source integration
blocked on the #5358 → #5326 → #5306/#5293 chain. Silently skipping the update
is rejected because it loses the request and obscures a running-versus-disk
revision mismatch.

## Load-bearing assumptions

| Assumption | Status | Verification method | Concrete evidence or plan | If wrong |
| --- | --- | --- | --- | --- |
| A bootstrap can prevent a legacy worker from starting the old trigger before the first affected merge | Pending | Authorized devcontainer exercise on the actual worker boot revision | No bootstrap capability is currently established | Do not activate the policy or remove existing blockers |
| #5326 can supply task-safe, recoverable drain ownership | Pending | Supported SDK/server lifecycle matrix | #5326 and #5358 own the implementation and evidence | Reconciliation remains deferred |
| Compatibility can be established for each pinned target | Pending | Exact checkout, dependency and schema preflight | Proposed reconciliation acceptance evidence | Unknown targets remain blocked |

## Prior-RDR impact

The decision preserves the development updater's existing graceful stop/start,
readiness verification, finite budgets, and truthful running-revision contract.
It does not waive repository review, CI, security, migration, scope, source
acceptance, or technical merge blockers.

## Rollout Guard

The policy is default-off and has no enablement surface in this proposal.
Owner acceptance, Final LID handoff, an authorized bootstrap, and successful
devcontainer evidence are all required before a guarded implementation can be
enabled. Merging this RDR or any future recorder code must not activate it.

## Minimum viable validation

At the exact tested revision and devcontainer environment: merge a green
service PR with unsupported or active workers; prove that source integration
records a visible deferred request without operating change; then, after the
supported prerequisites, prove one compatible target adopts safely. Cover mixed
revision/dependency/schema compatibility, timeout, updater crash, retry
exhaustion, restart failure, sustained arrivals, multiple merges during drain,
and idempotent reconciliation. Human inspection must verify the bootstrap and
the absence of a production deployment.

## LID handoff

- HLD: [high-level design](../high-level-design.md) remains consistent: source
  authority and worker adoption evidence remain distinct.
- Owning LLD: [development-environment update](../intent/development-environment-update/development-environment-update-design.md).
- EARS: [DEVELOPMENT-ENVIRONMENT-UPDATE-007 and -008](../intent/development-environment-update/development-environment-update-specs.md).
- Implementation issue prerequisite: Blocked by Final RDR-084, verified
  bootstrap, and the #5293/#5326/#5306/#5358 release conditions.

## Finalization record

Required before Final: reconcile the legacy-trigger bootstrap with current
worker histories, verify each load-bearing assumption, and obtain an owner
decision on this exact RDR revision. No source or operating behavior is
authorized by this Proposed record.

## Closeout and post-mortem trigger

The #5374 criterion closeout must map every EARS claim to committed code,
test results and devcontainer evidence. An unintended update start, admission
reopening during a live drain, or a false worker-adopted report triggers an
operational post-mortem before rollout expands.
