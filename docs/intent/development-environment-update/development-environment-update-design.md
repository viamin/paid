---
parent: PAID
prefix: DEVELOPMENT-ENVIRONMENT-UPDATE
---

# Low-Level Design: Development Environment Update

## Purpose

`bin/dev-update` updates a local development checkout without treating local
Git state as disposable. It must leave an operator with an actionable failure
instead of continuing an update from an unknown working-tree state, and it must
only claim a restart-worthy change was adopted once the long-lived worker
processes provably run the updated code.

Merge-triggered updates first respect the known-good recovery executor pin
(`PAID_EXECUTOR_REVISION`). A pinned process reports a skipped update before
reading GitHub changes or launching `bin/dev-update`. This leaves explicit
operator adoption and recovery available without making automatic updates
responsible for choosing a new known-good revision (MAIN-CI-010).

## Source Integration and Operating Adoption

Source integration and operating adoption are separate outcomes. A repository
merge records that source acceptance completed; it does not establish that a
checkout changed, dependencies were prepared, migrations ran, or the workers
serving work booted the merged revision. The current `GitHubPollWorkflow`
calls `TriggerDevEnvironmentUpdateActivity` after `MergePullRequestActivity`
reports `merged: true`, including when it only observes an already-merged pull
request. The activity then fetches changed paths and can spawn `bin/dev-update`.
That is the only automatic post-merge operating trigger.

`bin/dev-update` may pull a checkout, install dependencies through setup, run
migrations, stop and start supervised processes, and verify worker readiness.
Those operations are one operating transaction and cannot be split or deferred
independently: migrations cannot be represented as complete before their
checkout and dependency target are pinned, and a worker restart cannot be
represented as adoption before its readiness identity matches that target. The
GitHub merge itself remains a source operation. Webhook closeout handling
records observations only and does not perform a development update.

RDR-084 proposes a default-off deferred-adoption policy. When, and only when,
that RDR is Final and its bootstrap prerequisite has been verified, the
post-merge path will durably record a request pinned to the merged revision,
changed paths, source pull request, and source-acceptance evidence instead of
starting `bin/dev-update`. The request will preserve every contributing source
pull request while coalescing its eligible operating target to the newest
compatible revision. It will expose source merged, checkout updated, draining,
adoption deferred, restart failed, and worker adopted separately, including
expected and running revisions, bounded active counts, elapsed time, and an
actionable release condition. A successful pull is not adoption evidence.

The policy is deliberately not activated by this implementation. Existing
workers can still execute the legacy trigger, so enabling a new source-side
gate after it merges cannot protect the first affected merge. The required
bootstrap must be authorized and tested before any affected source merge; it
must prevent legacy-trigger update start without disabling unrelated
self-repository behavior. Until then, current technical merge blockers and
the #5293, #5326, #5306, and #5358 release conditions remain independent and
unchanged.

After the supported task-safe quiescence capability exists, a separate
operator-authorized reconciliation path will recheck the pinned target,
source scope, checkout/dependency/schema compatibility, worker identity and
drain readiness before starting an operating update. Unknown compatibility,
an active or ambiguous owner, timeout, crash, retry exhaustion, or restart
failure remains deferred and visible. Reconciliation is bounded and
idempotent; it neither cancels active owners nor enlarges attempts, deadlines,
shutdown budgets, or admission limits. It records an abandoned drain only
after distinguishing it from a live updater, and never reopens admission
during a live stop/adoption boundary.

## Auto-Stash Safety

Before pulling, the updater may temporarily stash a dirty working tree. The
stash is invocation-owned state: it records that state only after `git stash
push --include-untracked` succeeds **and** `refs/stash` actually changed. Exit
status alone is insufficient because a concurrent process can clean the tree
between the dirty check and the push, leaving Git to exit 0 with "No local
changes to save" while a pre-existing `dev-update-autostash` entry still sits
at the top of the stash stack. If that command fails, the updater records one
`git-stash` failure and stops before `git pull`; it neither restores nor
alters any stash entry. In particular, it never removes a Git lock because a
lock can be owned by another Git process. When the failing update had already
stopped Overmind (a migration-triggered full restart stops it before pulling),
the updater attempts a recovery start before exiting, like every other
post-stop failure path; when this invocation never stopped Overmind, the
recovery attempt is a no-op.

Only a stash created by the current updater invocation is eligible for the
later `git stash pop`. A failed stash attempt — or a successful push that
created no stash entry — leaves the working tree and any pre-existing
`dev-update-autostash` entries untouched.

## Worker-Loaded Change Classification

The dev environment runs long-lived worker processes (`worker_poll`,
`worker_agent` from the Procfile, plus the GoodJob `jobs` process) that boot
Rails once and keep the constants they loaded. A lightweight update that only
pulls cannot make those processes run new code: wrapping each activity in
`Rails.application.executor` does not reload classes a worker process already
resolved. The updater therefore treats changes to worker-loaded application
code — `app/temporal/`, `app/services/`, `app/models/`, `app/jobs/` — plus
their supported runtime dependencies (`config/`, `db/migrate/`, `bin/`, `lib/`,
`Procfile*`, `Gemfile`/lockfiles, `package.json`/lockfiles) as
restart-worthy, on both classification paths:

- `bin/dev-update#restart_required_for_file` for files observed locally
  (trigger context and pull diff).
- `Activities::TriggerDevEnvironmentUpdateActivity::FULL_RESTART_PATTERNS` for
  files reported by the GitHub API before spawning the updater.

The two pattern lists are one contract duplicated across process boundaries
(one bash, one Ruby); they must change together. Only changes that no
long-lived process retains — docs, specs, web-autoloaded controllers/views/
JavaScript/CSS — remain lightweight, and the lightweight completion message
("Rails will autoload changes") stays valid only for that reduced set.

## Effective Worker Adoption Verification

A completed restart is not proof of adoption: workers can come back healthy
while still running old code (for example, a failed checkout or a stale
process). Workers already publish readiness metadata through
`Paid::WorkerReadiness` flag files; the readiness payload includes the
checkout revision the worker booted from (HEAD SHA in development,
`PAID_DEPLOYED_REVISION` when set). The revision is a public commit identity —
the payload must never carry secrets, credential payloads, or secret-bearing
process arguments.

After a restart becomes Overmind-healthy, the updater waits (bounded polling)
for both Temporal worker readiness files (`poll` and `agent` modes under the
system tmpdir) to report the post-update `git rev-parse HEAD`. When the
updater's own `git rev-parse HEAD` fails after the restart, there is no
expected revision to compare against, so verification fails closed with an
actionable error rather than being skipped — an unverifiable adoption is not
a successful one. When a worker fails to report, reports an unknown
revision, or reports a stale revision within the budget, the updater fails
loudly instead of declaring the update complete — a silent "Rails will
autoload changes" claim is exactly the gap this closes. The restart itself
stays on the existing graceful Overmind path
(stop → setup → start), preserving active workflow/activity ownership, replay
compatibility, retained results, bounded retry/budget policies, and
control-queue routing; the updater never force-kills active owners to speed
adoption.

The same readiness contract has one read-only recorder consumer: the
allowlisted worker-adoption measurement. Worker processes publish their own
readiness identity — PID, boot time, raw boot revision, boot-time deployment
identity, and a periodic
heartbeat — as durable per-process-boot observations in the shared application
database. This preserves overlapping old and new instances during a rolling
deploy, and the measurement requires every fresh instance of the fixed
`poll`/`agent` roles to carry the current deployment identity. It does not
accept a host path, run a host command, or inspect process arguments,
environment, or credentials, and it never reads another role's filesystem or PID namespace. Its persisted
collection receipt is owned by the trusted-measurements boundary. The raw boot
revision remains the updater's commit-adoption contract; the recorder uses the
separate complete boot-time deployment identity so later same-HEAD source drift
cannot be accepted. The Temporal worker captures that complete identity before
Rails loads application code and compares it with a second snapshot after its
routes, activities, workflows, and worker registrations are constructed. The
first snapshot uses only Ruby standard-library behavior because Rails and
Active Support are not loaded yet in development or production. It
refuses startup before readiness publication or polling when the snapshots
differ, so a source edit during boot cannot be represented as loaded worker
code. The readiness facts remain evidence about worker adoption
only and do not attest
application-level behavior.

## Temporal Worker Quiescence Before Restart

Activity-body counts are observability only: a Temporal task can already be
reserved by a long poll before Ruby enters an activity body. The updater consumes
the public slot-supplier protocol in `TEMPORAL-ORCHESTRATION-021`. It resolves
actual worker descendants of the live supervisor entries, with PID/start-time,
workspace and launch-mode checks. Another genuine worker's marker cannot cover
the supervised process. Missing, uncovered, duplicate or changing workers defer.
One both-mode worker can cover both logical roles without double-locking its
physical admission inode. `bin/temporal_worker` binds its resolved launch mode
before readiness publication, so implicit and explicit `both` launches publish
the canonical `paid-worker-ready-temporal_worker-both` path. An old unsuffixed
`paid-worker-ready-temporal_worker` marker is legacy evidence that defers
admission rather than an alternate producer path. The controller fences both
paths before a target
can start, and coalesces that physical path for both logical roles.

The standalone controller closes renewal on every role before waiting for
reservation-to-release shared ownership, including unused poll and eager
reservations. Only complete exclusive ownership and an unchanged actual cohort
authorize stop. Controller lock and control-pipe descriptors never reach
restarted services. The generation remains fenced through stop, setup and new
target boot verification. Every original PID/start-time instance must be proved
gone before reopening; unknown visibility is not absence. Interrupted
acknowledged updates keep persistent requests closed and expose an explicit
recovery action for unchanged, known mixed, stopped or verified target phases.
Mixed or unknown cohorts never silently reopen. `bin/dev-update --recover`
uses the recorded target and readiness directory. It continues stop/setup/start
for known unchanged, mixed or stopped cohorts, starts without repeating completed
setup when that phase was recorded, and verifies a completed target without a
new stop or pull. Unsupported journal coverage or unknown identities defer;
recovery retains normal Git-failure-lock handling and never renews actor
allowances. Migration-sensitive updates
fetch and pin the exact target before draining; the later fast-forward pull
cannot silently select a newer main. The Bash client retains its original
CLOEXEC coprocess descriptors, reads durable completion before closing them,
and reaps only a verified controller instance through a pidfd. A reused PID or
unknown process identity never authorizes a signal. Once a stop may have begun,
a failed setup does not automatically restart or reopen the fenced cohort.

Missing readiness metadata is not itself evidence that no worker is running: a
worker can fail before it marks ready, or its flag can be removed, while the
supervisor keeps the process. The deferral therefore also applies when metadata
is missing and a running Overmind still reports Temporal worker processes. It
also applies when the control socket is absent but a same-workspace orphaned
Overmind tmux session that the stop path would force-kill still hosts a
`worker_poll`/`worker_agent` window — a missing socket cannot be quit
gracefully, so stopping it would interrupt that worker without acknowledgement.
The update proceeds without quiescence only when the supervisor state verifies
no Temporal worker will be stopped (the configured Overmind Unix control socket
is absent and no such orphaned worker-bearing session exists, or a successful
status inspection reports no `worker_poll`/`worker_agent` processes). When
status fails, a present socket must positively reject a local connection as
stale and no such orphaned worker-bearing session may exist; any other failure
is unknown, not proof that no worker is running. An
orphaned session that cannot be inspected is not drained: the stop path fails
before setup on it (`RAILS-CONTROL-PLANE-019`) rather than force-killing it.

`TEMPORAL-ORCHESTRATION-021` owns the SDK contract and real verification.
Unsupported legacy workers still defer automatically. Their initial adoption
requires the separate closed-producer, naturally completed owner and pinned-run
idle-control maintenance procedure in the quiescence decision. This updater
does not create that authorization, cancel an owner, reset attempts, enlarge
task or shutdown budgets, or change control queues. Pre-ACK timeout removes only
the caller's generation; pre-stop abort reopens only unchanged workers.

## Decisions & Alternatives

| Decision | Chosen | Alternatives Considered | Rationale |
| --- | --- | --- | --- |
| Failed auto-stash handling | Abort before pulling, record one `git-stash` failure, and attempt a recovery start when this update stopped Overmind | Continue to pull; pop a presumed stash; exit without recovering | A failed stash leaves no invocation-owned entry and continuing can create misleading secondary failures; leaving dev down after a pre-pull stop would strand the environment. |
| Stash ownership detection | Compare `refs/stash` before and after the push | Trust the push exit status alone | Exit 0 can mean "No local changes to save" when the tree is cleaned concurrently; only a moved ref proves this invocation created an entry. |
| Git lock handling | Surface the Git failure for operator resolution | Remove lock files automatically | The updater cannot determine whether a lock belongs to a live Git process. |
| Worker-loaded code classification | Treat `app/services/`, `app/models/`, `app/jobs/` (with `app/temporal/` and runtime dependencies) as restart-worthy on both the bash and activity pattern lists | Keep claiming Rails autoloads them; classify only `app/temporal/` | Worker processes boot Rails once and retain resolved constants; the operating evidence (#5293) shows service merges completing as "lightweight" while the pre-update workers kept serving. Controllers/views/JS/docs remain lightweight because no long-lived worker retains them. |
| Adoption proof | Compare the worker readiness payload revision to post-pull HEAD, fail-closed on mismatch/timeout/unresolvable HEAD | Trust Overmind health alone; skip verification when HEAD cannot be resolved; parse `ps` arguments or environment | Process health does not distinguish on-disk checkout from running worker code, and an unknown expected revision proves nothing about adoption; process arguments/env risk exposing secrets and are not a stable contract. |
| Restart mechanism | Existing graceful Overmind stop/start path unchanged | Force-kill active workers, widen shutdown timeouts, reset failed runs | Preserves workflow/activity ownership, replay compatibility, retained results, and bounded retry/budget policies. |
| Temporal worker quiescence | Consume the verified two-stage public SDK protocol for the actual supervisor cohort, retaining controller ownership through target boot verification; defer unsupported legacy workers | Activity-body file locks; sequential idle snapshots; shutdown as an admission fence; blocking notification callbacks; treating missing metadata as absence | Outstanding poll/eager reservations must settle before stop. Unknown identities cannot authorize replacement, and fresh target markers cannot prove the old process exited. See `TEMPORAL-ORCHESTRATION-021`. |
| Recorder source boundary | Fixed role-specific readiness observations with typed public fields | Cross-container file reads, generic file readers, or process inspection | Preserves the existing safe readiness contract without making host filesystem/process access operator-controlled, and works across the independent role containers. |
| Startup identity boundary | Snapshot before application loading and verify after worker construction | Capture only when readiness starts; reload application code after drift | A final-only snapshot can describe source newer than constants already loaded during boot; refusing the raced startup is deterministic and avoids unsafe generic reload behavior. |
| Post-merge policy | Keep source integration distinct from a default-off, durable deferred operating-adoption request | Continue coupling all source merges to `bin/dev-update`; silently suppress updates | A reviewed source change needs its normal source gates, but it cannot honestly claim an operating change without compatibility, quiescence, and boot evidence. Suppression loses work; coupling lets an unsafe legacy updater decide operating state. |

## References

- `bin/dev-update`
- `bin/temporal_worker`
- `lib/paid/worker_readiness.rb`
- `app/temporal/activities/trigger_dev_environment_update_activity.rb`
- `spec/lib/dev_update_spec.rb`
- `spec/temporal/activities/trigger_dev_environment_update_activity_spec.rb`
- `spec/lib/paid/worker_readiness_spec.rb`
