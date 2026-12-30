---
parent: PAID
prefix: MAIN-CI
---

# Default-branch CI recovery

## Boundary and policy

PR repair does not cover failures discovered after merge. An opt-in project
policy under `review_settings.main_ci_recovery` names required full-verification
workflow paths and a known-good executor revision. GitHub webhook completion
signals are authenticated with the existing repository HMAC boundary. Events
only wake reconciliation; GitHub API reads establish the current default branch,
exact SHA, workflow identity, and result. A periodic sweep reconciles missed
signals. Missing or truncated evidence never establishes full green coverage.

Periodic sweep enqueueing retains at most one unclaimed pending delivery through
GoodJob concurrency controls. A transaction-scoped GoodJob advisory lock covers
the pending check through insertion and any enclosing transaction, so concurrent
producers cannot both admit an unseen delivery. Contending requests coalesce
without waiting for the producer. A running sweep permits one trailing refresh; later
periodic deliveries remain eligible after completion or failure. Each sweep reads
current active opt-in state. Coalescing does not discard existing delivery history
or change queue priority, worker concurrency or reconciliation authorization.

A tenant-scoped state row serializes the project's current failure episode and
last fully verified green default-branch revision. Reconciliation rereads the
branch before committing a transition; stale events cannot clear or reopen a
newer episode. Complete required push workflows must succeed at the current tip
before the state becomes healthy. The verified revision and full-run provenance
are the publication boundary for future Crystalball maps; a map artifact alone
cannot clear recovery.

## Recovery and authority

A confirmed main failure records bounded redacted logs, job identifiers and
failing RSpec locations before repair dispatch or infrastructure retry. Known
infrastructure failures receive at most one complete-workflow rerun per failed run.
All shard receipts must belong to that retry attempt; reusing successful jobs
from an earlier attempt cannot establish complete verification.
After the initial retry-request grace period, observe the claimed run before
dispatching coding against its failure evidence. Active, successful or unavailable
retry observations wait for reconciliation; only a confirmed terminal failure
permits coding repair. Observation never renews the infrastructure retry claim.
When complete current-main verification resolves an episode, retain its redacted
evidence in a ten-episode history and clear active failure examples and retry
claims. A later episode must not inherit those claims, including when GitHub
reuses a workflow run ID for a newer attempt. The healthy transition retains the
resolved episode identifier in its audit event.
Other failures enter the existing isolated create-PR agent flow, with a bounded
attempt count and existing budget, trust, project activation and runner admission.
The repair prompt includes the verified baseline, failure episode, actual
candidate history, and mandatory failing examples plus normal verification.
A tested revert is preferred only when attribution and rollback safety are
established by the agent; ambiguous history, data/schema changes, or unsafe
reverts require fix-forward work or an explicit decision. No code is executed on
the host from the failing revision, and no main reset, force push, or database
rollback is authorized. The recovery control plane remains on its configured
known-good revision; enabling policy requires that revision to have full green
verification evidence.

Active failure state is an internal technical merge blocker for ordinary PRs,
including final merge and credential fallback paths. The recovery lane admits
only a PR produced by the exact recorded repair run for that episode, at its
recorded result head, after complete current-head verification and the existing
review/authorization gates. It is not a label-based bypass. Recovery is prioritized
using existing coding priority and capacity, without changing account fairness.

Reconciliation rechecks active opt-in after locking and reloading the project,
before provider calls or state changes. Stale queued work cannot bypass an owner
disabling recovery.

Dispatch refreshes persisted policy before claiming a repair or infrastructure
retry and requires recovery to remain enabled. The same policy snapshot supplies
the required workflows in the repair prompt and metadata.

Final merge checks bypass the executor's query cache for recovery policy,
state and the recorded repair run. Policy reads bind the same
project, account and repository. Enabling recovery after a project object was loaded must
still enforce the stop; a missing or repointed project cannot authorize a merge.

## Rollout and acceptance

The feature is disabled by default. Devcontainer rehearsal uses simulated GitHub
responses and isolated databases; no live main failure or destructive recovery
experiment is part of acceptance. Record observation, dispatch and verified-green
timestamps. Sub-minute dispatch is an event-delivery target, not a suite-runtime
promise. Publication of actual Crystalball artifacts belongs to #5472 and must
consume this verified baseline rather than PR-selected coverage. Enable selective
PR execution only after the failure/blocker/repair/full-green/unblock rehearsal.

## Owner configuration

Configuration is an authorized project-settings console operation. The PR review
settings form exposes the opt-in, required workflow paths, and executor revision;
ordinary callers that omit the recovery settings preserve the existing policy. Set
`review_settings["main_ci_recovery"]` to an object with
`enabled: true`, `required_workflows: [".github/workflows/ci.yml", ...]`, and
`executor_revision: "<40-character known-good control-plane revision>"`.
The running control plane must have matching `PAID_EXECUTOR_REVISION`. That
operator assertion must describe the actual running revision and its full-green
acceptance evidence; it does not verify or deploy an executor automatically.
Existing projects remain disabled and need no configuration migration.

A configured `PAID_EXECUTOR_REVISION` also suppresses merge-triggered automatic
development updates before fetching changed files or spawning the updater. A
known-good recovery checkout must not follow unverified main after a merge.
Deliberate operator adoption and recovery remain explicit operations; operators
must validate the new source and update the revision assertion together.

Required paths must execute complete verification for main pushes and recovery
PRs. A workflow that also supports selected ordinary PRs remains eligible only
with the forced-full recovery route and verified full-scope receipts described
below. Selected evidence cannot establish repaired-main or recovery-PR green.
Do not enable selective tests using this feature alone.
Missing state or coverage blocks merges for an enabled project. Reconcile an
initial full-green baseline before enabling normal automation. After two failed
repair attempts, retain the technical stop for investigation; no human hold
label is added automatically. Infrastructure retries wait up to five minutes
for an ambiguous request before allowing bounded repair dispatch.

Recent failed push runs are inspected when current verification is incomplete.
After a verified baseline exists, only failures ahead of that baseline may
start an episode. Historical failures behind repaired main cannot recreate it.
No CI runs are cancelled and no runner capacity is added.

## Selective CI evidence

When the current default-branch test-impact policy enables selective mode,
final merge authorization reads the current PR/default-branch identities and
current CI attempt's successful `test` job. Its successful verification step
must name full or selected scope plus the tested base and integration revisions.
Missing, duplicate or failed scope evidence blocks authorization. When a caller
omits the provider merge head, resolve fresh PR refs and pin the final merge
request to that head before authorizing it. Provider merge writes must target
the configured project repository; case differences do not change that identity. Full fallback
retains normal merge requirements. Selected evidence requires healthy fully
verified current main and an unchanged PR head. When automatic recovery is
enabled, the tested base must equal the current tip, the executor must be
available and its required workflow set must cover
all workflows required by the protected test-impact policy. Already-merged
observations retain the same persisted project/repository identity check. Current refs are read without the shared GET
cache. Policy absence preserves legacy full-verification behavior; unavailable
or malformed policy does not authorize selective evidence.

With automatic recovery disabled, the reviewed default-branch selective policy
may explicitly authorize manual recovery for auto-merge through
`selective_acceptance.manual_auto_merge: true`. Paid validates the policy using
the selector's rules. It checks the latest push runs and each named required job
at the current tip and verifies the full test scope on
that revision. A pending or failed push blocks the next selected merge until
the operator restores green main. A passing selected run may survive a main
advance when GitHub confirms that the tested base is an ancestor of the current
tip, both revisions have complete green push verification and the same
test-impact policy applies. The selected result covers the original integration
only. Changes introduced by combining it with later commits can surface in
the next full main run. The gate rechecks the PR and default refs
after reading provider evidence. Manual recovery needs no executor or stored
recovery state. A CI-only trial without explicit merge authorization retains
full-test merge requirements.

When the final CI gate denies a review auto-merge, the activity records the
reason on the blocked attempt. The next attempt checks fresh evidence.

Recovery branches created by Dispatch retain the `paid/main-ci-recovery-`
prefix. CI forces these PRs through full execution before prediction; the
recorded episode/head and ordinary review gates still govern repair admission.
This prefix can only request more verification, never bypass it.

The tested base is the actual CI merge parent, not the PR payload's historical
base OID. Final authorization rechecks the current default-branch tip over POST
for full fallback as well as selected proof, so a cached REST snapshot cannot
establish healthy current main. The repair exception retains its exact recorded
head and must still target the current default branch.
