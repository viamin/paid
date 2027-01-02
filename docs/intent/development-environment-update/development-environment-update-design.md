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

## Persistent Editor Cache Retention

Devcontainer startup runs `ruby .devcontainer/prune-editor-cache.rb --apply` against
the persistent `/vscode/vscode-server` volume and the editor owner's
`~/.vscode-server` directory. Image builds cannot reclaim those runtime assets.
Routine cleanup removes only entries older than seven days,
retaining the two newest server installations per architecture and two highest
numeric extension download versions per platform. Installed extensions may be
removed only when explicitly marked obsolete in `.obsolete`, absent from the
current `extensions.json` registry, and unused by live processes. Missing or
invalid metadata preserves installed extensions. Registered extensions, server links and
live process command lines, executable paths, mapped files and open files remain
protected. Unknown entries, directory symlinks and user/session data stay intact.
If a same-UID process's memory mappings or file descriptors cannot be read,
cleanup skips deletion because active editor assets cannot be ruled out.
Removal uses directory descriptors and refuses redirected cleanup roots.
Immediately before removal, cleanup compares the candidate's device, inode
and modification time with the inspected entry. A replacement can preserve
the original timestamp, so a timestamp match alone is insufficient.

A nonblocking lock serializes cleanup. Startup bounds it to 15 seconds, followed
by a two-second termination grace period; a visible warning allows startup to
continue after failure or timeout. Partial cleanup is safe to repeat. Without
`--apply` the command only previews. An operator may use `--min-age-days 0` for
one-time cleanup with the same version and active-use protections. Docker images,
workspaces and database volumes are outside this command's scope
(DEVELOPMENT-ENVIRONMENT-UPDATE-023).

## Source Integration and Operating Adoption

Source integration and operating adoption are separate outcomes. A repository
merge records that source acceptance completed; it does not establish that a
checkout changed, dependencies were prepared, migrations ran, or the workers
serving work booted the merged revision. The current `GitHubPollWorkflow`
calls `TriggerDevEnvironmentUpdateActivity` after `MergePullRequestActivity`
reports `merged: true`, including when it only observes an already-merged pull
request. The activity then fetches changed paths and can spawn `bin/dev-update`.
That is the only automatic post-merge operating trigger.

`bin/dev-update` may pull a checkout or prepare an immutable generation,
install dependencies through setup, run migrations, hand off supervised
processes, and verify worker readiness. Those are operating steps with explicit
ordering and evidence boundaries: a completed migration does not prove worker
adoption, and a worker handoff is not adoption until its readiness identity
matches the pinned target. The GitHub merge itself remains a source operation.
Webhook closeout handling records observations only and does not perform a
development update.

RDR-086 proposes a default-off deferred-adoption policy. When, and only when,
that RDR is Final and its bootstrap prerequisite has been verified, the
post-merge path will durably record a request pinned to the merged revision,
changed paths, source pull request, and source-acceptance evidence instead of
starting `bin/dev-update`. The request will preserve every contributing source
pull request while coalescing its eligible operating target to the newest
compatible revision. It will expose source merged, target prepared, draining,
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

## Database Retention

Development updates run required migrations but never prune worktree databases.
A removed worktree does not prove its database has no retained data. Operators
can inspect `bin/prune-worktree-databases` in its default dry-run mode; destructive
cleanup requires the separate database-safety confirmation and snapshot process.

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

The worker validates CLI and environment modes before Rails boot and publishes
the resolved mode to `TEMPORAL_WORKER_MODE`. CLI-only role launches therefore
use the same distinct readiness files as environment-configured launches;
conflicting modes fail before application initialization.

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
allowances. A historical acknowledged generation recorded as stopped may be
explicitly retired through `ruby bin/lib/worker_admission.rb --mode retire` without
controlling today's workers. Retirement requires
serialized controller ownership, exact original-process absence, a stable
supervisor-identified current cohort covering both roles, and no request on any
recorded launch gate. Unknown identity, visibility, ownership or a changing
cohort defers retirement. Preserve the original journal in an owned archive and
record the observed current cohort separately. Retirement neither acknowledges
current quiescence nor authorizes stop, resume or adoption; a subsequent drain
must obtain its own complete acknowledgement.

Migration-sensitive updates
fetch and pin the exact target before draining; the later fast-forward pull
cannot silently select a newer main. The Bash client retains its original
CLOEXEC coprocess descriptors, reads durable completion before closing them,
and calls `bin/lib/worker_admission_cohort.rb` for discovery and cleanup.
The Ruby helper opens a Linux pidfd before checking controller identity and
uses that descriptor for every signal. A reused PID or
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

### Overmind status compatibility

The supported Overmind installation is the RubyGems distribution `bin/dev`
installs. RubyGems puts a generated Ruby launcher on PATH; before exec'ing the
native CLI that launcher validates tmux with `system("which tmux")`, which
prints the resolved tmux path on stdout ahead of every command's real output,
so a machine-read status would gain a first line the strict parser must
reject.

The normal supervisor invocation therefore resolves the native payload that
launcher wraps — the gem's `libexec/overmind`, selected the same way the
launcher's `Gem.activate_bin_path` activation selects the installed gem — and
invokes the payload directly with the launcher's PATH, the gem's prebuilt tmux
directory first when the gem ships one. This preserves the launcher's
argument passing, `OVERMIND_SOCKET` Unix control binding, exit status and
error output for start/status/stop/restart/quit without its stdout preamble,
so the supported installation yields a strictly parseable status response.
A command that is not the generated overmind launcher, or a gem whose payload
cannot be resolved, keeps the existing PATH invocation, and no general stdout
filtering or host command/path selection is introduced. Parser-side, accept
the single known wrapper preamble per DEVELOPMENT-ENVIRONMENT-UPDATE-009 and
retain strict table and process identity checks, so an unrecognized launcher
or wrapper still fails closed. Unknown output remains unavailable. Report
discovery failures separately from unsupported admission capability so a
failed status read does not misclassify capable workers as legacy. Dirty or
changed worker source still requires task-safe drained bootstrap before
immutable rolling generations.

## Migrations After Pull

Once a successful pull publishes migration files, `bin/dev-update` applies them
before checking worker admission, on both the full and promoted lightweight
paths. Worker admission can defer a restart, but cannot leave the live checkout
with an unapplied migration and Rails returning `PendingMigrationError`.
Known migration triggers still require safe admission before stopping and
pulling; a deferred pre-pull update does not change the checkout.

Migration execution is explicit, disables automatic schema dumping, and runs
once per invocation. A migration failure stops the update before restart and
is reported as a migration failure. Setup remains part of the stopped restart
path without orphan database pruning. Successful migration does not imply
worker adoption: failed admission still reports the update as deferred.

## Rolling Worker Updates

Manual and automatic updates enter `bin/dev-update`. Before pulling into a
worker's source checkout, the updater attempts a compatible rolling handoff.
The Ruby generation manager in `bin/lib/dev_worker_generations.rb` owns private, persistent state under
`tmp/dev-worker-generations`, detached immutable Git worktrees and separate
Overmind supervisors. It reuses `TEMPORAL-ORCHESTRATION-028` for admission,
shared capacity, exact process retirement and rollback. The application update
activity continues to invoke the same standalone updater.

Compatibility is conservative and cumulative: compare each loaded worker
revision and the control-plane checkout with the fetched target. Only activity,
service, model, job, presentation, documentation and test changes can roll
automatically. Workflow commands, configuration, structural migrations, dependencies,
worker infrastructure and unknown paths require drained maintenance. The updater
and its snapshot/generation controller scripts run outside worker execution
and may overlap; worker entrypoints, SDK/admission code and other bin/lib files
retain the drained requirement. A capable mutable primary cohort uses the local snapshot conversion below.
Legacy workers and supervisors that cannot isolate retirement retain the
existing drained bootstrap path.
After a managed generation exists, validation failures cannot fall through to
an unrelated whole-supervisor restart.

Devcontainer startup provisions the Docker networks and Qdrant before
application setup. An executor transition leaves startup to its recorded
operating workspace. An active managed generation uses the controller's
`startup` mode: live supervisors retain ownership; after a container restart,
readiness predating PID 1, absent recorded PIDs, no live operating services,
and refused supervisor sockets authorize relaunch of the recorded immutable
source and operating databases. Startup checks Ruby dependencies and signing identity,
and builds JavaScript and CSS before launching services. Asset preparation uses
the primary checkout's Yarn build commands and dependency tree; a failed build
defers, so a watcher waiting for an interactive package install cannot count as
prepared assets. Startup
recreates the shared slot pool through the workers, and verifies fresh Temporal
and GoodJob readiness. It does not pull, install dependencies, run migrations,
or replace an incomplete handoff. Unknown or partial state fails visibly.

Normal launch and cold startup share worker readiness verification. Cold startup
retains the old readiness records until workers replace them, then requires new
boot identities and unchanged operating databases/queues before accepting them.
It reuses the recorded standby Procfile and releases admission through the existing
handoff controller only after those checks and supervisor verification succeed.
A failed launch preserves those records for diagnosis or a safe retry. Supervisor
status uses the admission controller's bounded parser; retired Temporal rows in
the primary supervisor may remain dead while the dedicated worker supervisor
must be healthy. Later updater discovery recognizes the recorded operating
source as well as the primary checkout, with the same user and socket checks.
The worker supervisor runs from the immutable generation source. The primary
supervisor continues to run from the primary checkout so later fast-forwards
and web restarts adopt the checkout that `update_primary` advances.

Both cold recovery and same-boot re-runs verify the primary web service before
reporting startup success, mirroring the executor transition's web boundary:
within the startup observation budget, exactly one live descendant of the
primary supervisor's web row must run from the primary checkout, own every IPv4
loopback port-3000 listener, and answer `/up`, the compiled stylesheet, and the
compiled JavaScript bundle with non-empty 200 responses. The primary Rails
asset pipeline resolves each build's fingerprinted URL and compiled content.
The probe compares the served bytes with those compiled bytes, including
rewrites of asset references. A Puma process that is
merely running cannot satisfy startup while the application is unavailable;
the bounded probe retries until the web binds, and the last concrete failure
surfaces when the budget expires.

The generation manager uses `bin/lib/dev_worker_supervisor.rb` for Overmind
and tmux ownership, startup checks and signing environment discovery. The
Ruby launcher reads the three signing variables directly from the supervisor.
Only the verified digest enters the generation journal. The capacity
check in `bin/lib/dev_worker_capacity.rb` bounds available memory by the
container limit and uses the Rails connection pool to measure PostgreSQL
headroom against both worker profiles.

A replacement boots in standby with the operating database names and shared
slot pool, isolated readiness, inherited operating configuration and available
bootstrap memory and database connection headroom. Dependencies are checked, never installed or migrated by the
rolling path. Source and service identities are verified before admission.
Pending handoffs return a distinct status and retain both generations; the new
workers accept tasks while the old admitted tasks finish. Repeated invocations
resume the pinned handoff before fetching another target. The primary checkout
and other services update only after the old cohort is retired, preserving
old source files throughout execution. Web and GoodJob restart independently;
the updater never stops their supervisor to perform a rolling handoff.

`--drained` requests exclusive maintenance. Managed workers use the existing
SDK drain protocol and instance-bound retirement before the ordinary full
update can run. An active local snapshot can instead move to a clean, already
integrated main with prepared dependencies. The updater checks the frozen
Ruby bundle, the installed Yarn tree and primary web control before preparing
a standby. It repeats the checks under exclusive admission before retiring
the original workers. The acknowledgement belongs to the original immutable
source. The replacement stays fenced until the original processes exit.
GoodJob adoption and the primary web restart then use the ordinary main path.
Changes to workflow commands or runtime configuration still require separate
maintenance.

When clean managed main advances with new Rails migrations, the updater
pins the target before it drains. The old workers may own a local snapshot.
The controller verifies their stop receipt, stops web and GoodJob through
the primary supervisor, fast-forwards the primary checkout and runs the
ordinary migration task. The replacement starts in standby only after the
migration succeeds. GoodJob adopts the replacement source and web restarts
before the controller opens worker admission. Recovery uses the recorded
target and never repeats a completed migration step or replaces the target
with a later fetch. Dirty source, modified historical migrations, other
database files and mixed incompatible changes defer before drain.

A managed main update can roll a new, reversible column-comment migration
when the migration contains only literal comments and the matching schema
diff changes only that column's comment. The controller checks the committed
source without executing it to classify the change. It applies the single
version from the immutable target against the operating development database
before starting the standby, with automatic schema dumping disabled. No
primary checkout move is needed before retirement. A structural change, an
additional migration or an unrecognized Ruby expression still defers.

For ordinary managed maintenance, durable stop intent prevents repeated termination signals;
unknown process visibility and incomplete maintenance require recovery. A
verified stopped receipt is required to bypass the ordinary primary-cohort
drain, and remains pending until target readiness is verified. Migrations
retain the migration-before-post-pull-admission contract. The Ruby maintenance
controller in `bin/lib/dev_worker_maintenance.rb` owns the admission locks
through executor revalidation and stop intent. Recovery checks the original
acknowledgement and process absence before recording a stop. The stopped
journal is archived only after the primary cohort matches the current HEAD.
`--rollback` resumes the current handoff in reverse before retirement; retirement requires a new
forward update instead. Checkouts and journals are retained for diagnosis.

## Local worker snapshots

`bin/dev-update --snapshot` captures the current effective source on main into
a private local branch and worktree. The executor uses
`bin/lib/dev_worker_snapshot.rb` to fingerprint the editing checkout.
Normal commit hooks remain mandatory. The capture
preserves the primary HEAD, index, tracked edits and untracked source. Ignored
configuration is supplied through the existing operating-configuration path;
secret-looking paths, symlink edits, oversized captures, unresolved conflicts
and source races defer before worker admission. Snapshots include untracked
database source such as migrations; pinned accepted-source transitions fingerprint
those files without applying them to the target. Snapshots and their commit IDs
remain local and retained for recovery after admission. Failed unadmitted
captures remove only their own private branch and worktree, including failed
checkout hooks; primary source and pre-existing snapshots remain untouched.
An automatic upstream request requires normal integration first when its
revision is absent from the primary checkout. Explicit snapshot requests freeze
only the local tree, including when main is behind, without claiming upstream
adoption.

The generation manager calls `bin/lib/dev_worker_generation_snapshot.rb` for
snapshot preparation and bootstrap recovery. The Ruby controller validates
the source, captures the worktree and persists the generation journal. The
manager checks supervisor and capacity requirements before capture, launches
the recorded replacement and completes GoodJob adoption after activation.

The first snapshot conversion requires a capable primary cohort whose supervisor
allows worker-only retirement. Boot the frozen replacement in standby, validate
source, service identity and shared capacity, then drain and retire the exact
primary worker instances before releasing standby admission. Preserve web,
GoodJob, running owners, queued tasks and all budgets. Record launch and stop
intent before external effects. Unknown outcomes retain a recoverable journal;
never repeat a termination signal. Recovery verifies the same snapshot and
worker identities. An interrupted standby release can resume only for those
recorded replacement boots after proving the originals absent.

Subsequent snapshots compare the loaded immutable trees with the captured tree.
Only existing compatible-path changes may overlap; other changes defer to
maintenance. Reuse the shared-pool handoff and rollback protocol. A completed
local snapshot handoff does not merge its commit into main or restart web and
GoodJob, and never invokes setup or database pruning. Changes to the primary
workspace during an admitted handoff remain for the next snapshot. Upstream update requests require upstream integration before snapshotting an active
local generation. They preserve the snapshot when the upstream revision is absent.

### Automatic local adoption

Local development operators can opt in with `bin/dev-local-updates --enable`.
The repository-local Git setting `paid.autoLocalSnapshots` defaults to false and
stays outside versioned source. `--disable` prevents
new automatic snapshots; it does not interrupt an admitted handoff. `--status`
reports the setting and last observed update result. The primary development
supervisor runs `bin/dev-local-updates --watch` through
`bin/lib/dev_local_updates.rb`; an existing environment can
start that watcher independently without restarting its services.

On a clean managed checkout, a post-merge update follows upstream main even
when a local snapshot owns the workers. It checks the cumulative diff against
both the checkout and the loaded workers. If the snapshot has the same files
as the target but a different commit, the handoff still adopts the exact
upstream revision. It verifies primary web supervisor availability before
launch because the final step requires a web restart. Rollback restores the
prior snapshot identity and receipt.
The watcher recognizes a completed main update when the clean primary and
worker source both match the adopted revision and GoodJob has adopted it.
An edit during verification remains eligible for a later local snapshot.

With the opt-in, an automatic update on a dirty checkout may enter the
snapshot controller after upstream integration. Without it, local edits defer
the update. The watcher also detects local
HEAD, index and source-content changes through the bounded snapshot input
fingerprint, coalescing edits until ten seconds of quiet. It invokes the same
snapshot updater without fetching or claiming adoption of absent upstream code.
When the watcher sees an active local snapshot and clean main already matches
the local origin/main ref, the controller selects that exact commit. Explicit
snapshots still freeze local inputs. The automatic main path can use the
exclusive dependency handoff for an already prepared checkout. It never
installs dependencies or widens rolling compatibility to workflow or structural schema changes.
Known incompatible initial baselines defer before capture or commit hooks, and
compatibility is checked again against the captured commit. Only development on
main is eligible. Executor pins, ambiguous input, source races, incompatible
baselines and pending maintenance remain deferred. No
setting authorizes dependency setup, migration, forced retirement or widened
budgets. Pending handoffs and incomplete GoodJob adoption retain their target
and resume before a newer capture, including requests from post-merge updates.
A new pinned revision cannot claim success while an older adoption is pending.

One watcher per workspace serializes observations, while the existing generation
lock serializes all actual handoffs, including post-merge requests. The watcher
records disabled, waiting, adopting, pending, deferred and verified states in
private operational metadata. Successful unchanged source is suppressed across
watcher restarts; failed inputs are retried at most every five minutes and
pending handoffs every thirty seconds. Edits during an update remain eligible
for the next quiet capture. Disabling the setting or stopping the watcher never
cancels an update or its admitted owners. Verification requires the active
controller journal's full-workspace snapshot signature and revision, a clean
snapshot checkout and matching completed GoodJob adoption. An attempted
fingerprint, updater exit, rollback to another source or partial pinned commit
cannot establish full-workspace adoption. Cached observations are rechecked
against native state before suppressing an update. Status reports whether the
watcher holds its workspace lock separately from its last adoption observation.
Malformed observation metadata defers automatic updates while leaving the
operator able to disable the setting.

Trusted worker adoption retains the primary deployment identity as its evidence
context. For an active local snapshot, resolve worker identity only when the
private journal binds that unchanged primary fingerprint to a clean snapshot
commit. A primary edit, snapshot mutation or invalid journal leaves adoption
unknown. Production continues to use database observations and its explicit
deployment identity without consulting local generation files.

A stale primary socket alone does not authorize orphan retirement. A capable
cohort may convert from orphaned tmux panes only after bounded process discovery
finds no live primary Overmind, verifies both exact worker-wrapper/pane chains
under one owned tmux server, and confirms the wrapper source is unchanged from
the loaded revision. All original launch paths remain fenced through verified
retirement. Unknown supervision continues to defer; other panes are preserved.

Untracked `WORKLOG.md`, `in_progress_sessions.md` and
`docs/auto-pick-unblock-queue-*.md` are operational
notes. Keep them in the primary checkout and declare their exclusion in the
snapshot receipt. Continue binding the original primary fingerprint, including
those notes, so concurrent edits remain detectable. Tracked documentation and
other untracked source retain normal capture and hooks. `.devcontainer` is a
source directory, including newly added startup scripts; its files retain all
secret, symlink, mode and size checks.

## Development signing configuration

Immutable worker snapshots share the primary Rails development fallback secret
through an ignored `tmp/local_secret.txt` link created before either role starts.
A separate generated key breaks worker-signed credential delivery to the primary
web application. Parallel first boots can also read Rails' fallback file while
it is still empty. The updater neither generates a replacement primary key nor
copies secret values into Git, launch arguments, metadata or logs.

The primary web application boots under Overmind, so the running supervisor's
environment decides which key the primary resolves. During initial snapshot
conversion after Overmind exits, the verified tmux server still owns the
original service panes. Use its signing variables only when the captured
worker identities still match live readiness, both verified worker chains
share that server and its web listener and both workers agree with it.
For a later rolling update, the primary web pane remains on the original
tmux server while the worker roles run in the previous immutable generation.
Verify that generation's live readiness and source, require agreement with
the primary server and web listener, and match its recorded signing digest
before launching. Bind the listener to the exact Overmind web pane and
`bin/dev-web` parent. Puma can overwrite the environment when it changes
its process title. In that case, verify the Ruby listener and use the live
web launcher's environment as the web-side observation.
If the supervisor environment cannot be verified, defer before sharing
configuration or starting a replacement.
The replacement worker
resolves the key with the same environment variables, and the updater compares a
digest of the key both workspaces resolve before either role starts. A worker
that resolves another source signs credentials the primary cannot verify, so a
differing digest defers without changing running workers.

Rails resolves the key from `SECRET_KEY_BASE`, then the encrypted credentials,
then the local fallback file. The application never reads dotenv files, so the
updater reads no dotenv file when it resolves the key either. A secret exported
only in the shell that runs the updater is not the primary's secret and is not
inherited by the replacement worker.

When no fallback file exists, the updater accepts only verified explicit
`SECRET_KEY_BASE` or encrypted-credential configuration. Empty primary files,
conflicting snapshot files and unsafe temporary directories defer without
changing running workers. Rails writes a new fallback key when its file is
missing. Symlinked primary fallback files or primary temporary directories
defer rather than sharing an externally mutable input. The updater re-verifies
the shared link immediately before either role launches and refuses to start
when the primary's file has gone.
The generation records the verified key digest. Immediately before launch,
both workspaces must still resolve that digest, including explicit environment
and encrypted-credential sources; changed signing inputs defer.
A started generation's signing configuration is never rewritten. The Ruby
launcher in `bin/lib/dev_worker_launch.rb` records launch intent before invoking
Overmind and checks fresh worker readiness against the pinned source. Recovery
checks the existing supervisor and signing identity before reusing a launch.
Signing-key
rotation requires coordinated web/worker adoption.

## Pinned compatible local source

An unrelated incompatible edit in the primary workspace must not require
reverting that edit or weakening compatibility checks to adopt a reviewed worker
repair. `bin/dev-update --snapshot-revision COMMIT_SHA` selects a committed full
SHA descending from every current immutable local worker source and from the
current primary HEAD. It is available only after immutable local generation
ownership exists, and a request against a recorded bootstrap or a drained
maintenance defers instead of resuming or consuming that recorded work. The
primary checkout runs web and GoodJob, so a worker source behind the primary
HEAD would run older code than the services that hand it work; requiring that
ancestry keeps the replacement source aligned with the checkout those services
run. The existing cumulative change classifier still rejects workflow, schema,
dependency and configuration changes that require coordinated maintenance.
Standby readiness, shared budgets, SDK draining, instance-bound retirement,
rollback and pinned recovery are unchanged.

The selected worktree must remain clean after checkout hooks, and the primary
source fingerprint must remain unchanged during capture. No pending primary
edits enter the selected tree. Receipts identify the selected commit and excluded
primary paths, retaining the observed primary fingerprint for audit only. Their
`primary_deployment_revision` is null: an explicit subset cannot certify adoption
of the entire dirty workspace. Automatic updates continue to use ordinary capture;
they do not choose a partial revision on the operator's behalf.

## GoodJob Source Adoption

The dedicated development GoodJob worker consumes the same committed generation
as the Temporal workers. An adopted Temporal handoff alone does not establish
GoodJob adoption. Before updating mutable primary source, the updater requires
a fresh process-bound GoodJob readiness receipt for the target source.
The Ruby updater in `bin/lib/dev_worker_adoption.rb` persists the receipt
and its process identity. A changed receipt from the same process defers
adoption. A fresh process can establish a new baseline. The updater verifies
the adopted Temporal source and clean primary checkout before fast-forwarding,
syncing prompt defaults and restarting web.

The worker observes the owned generation journal at `adopted` or `active`,
validates its exact clean committed source, and boots a non-fetching preflight
against the current database and unchanged queue/thread configuration. It then
uses GoodJob's public `Capsule#shutdown(timeout: nil)` to stop fetching and cron
without interrupting admitted work. It replaces its own process image only
after `Capsule#shutdown?` acknowledges completion and source is revalidated.
Both the preflight and the process image replacement build the child
environment from the target checkout: inherited Bundler gemfile and lockfile
selections — including the `BUNDLE_LOCKFILE` Bundler 4 sets for the parent
checkout — are cleared for the child, so Bundler pairs the target Gemfile with
the lockfile beside it even when the two checkouts pin different locked
dependencies. The parent worker keeps its own environment, and neither
checkout is modified.
The existing supervisor retains ownership; there is no second fetching worker,
job rewrite, retry reset, additional concurrency, or timed signal escalation.
A pending drain remains pending across updater observation timeouts.

The pinned worker captures source identity before Rails boot and verifies it
before polling, including after replacement. Database identity and queue/thread
configuration must match the preflight receipt. Unknown or changed source,
failed preflight, stale readiness, and workers lacking this protocol defer
adoption. Legacy workers require a separately safe bootstrap; the updater does
not signal an active legacy worker to install the protocol. Web adoption remains
separate, and no receipt attests the dirty primary checkout as deployed.

A pending GoodJob adoption does not fence an already serving local Temporal
generation or prevent another compatible pinned Temporal update. The updater
continues to report pending GoodJob adoption separately. Mutable primary source
updates still wait for GoodJob to leave that source.

## Accepted executor workspaces

An explicit executor transition may replace a local snapshot cohort with a
separate, clean checkout of an accepted main revision. The editing checkout,
its index, tracked edits, untracked source, working notes and private snapshots
remain intact. Web, GoodJob and both Temporal roles must ultimately run from
the accepted checkout; moving only the Temporal workers does not establish an
accepted control plane.

The operator supplies the target worktree, exact revision, private readiness
directory and retained full-green verification evidence. Before admission,
validate that the worktree belongs to the same repository, is distinct from the
editing checkout, has clean committed source and has the requested revision.
Verify frozen dependencies, database and queued-work compatibility, operating
service identity, shared slot budgets and the required ignored configuration.
The Ruby handoff calls `bin/lib/dev_executor_preflight.rb` for source,
configuration and main-push evidence checks. The controller reads the policy
from the pinned Git revision and runs `bin/lib/dev_executor_probe.rb` through
the target's Rails runner. The probe observes job ownership and workflow replay
without taking claims. Only validated observations may authorize a stop.
Workflow bodies and the patch-guard registry normally match the old cohort.
For an AgentExecutionWorkflow-only transition, preflight must replay every open
execution against the target code before allowing a stop. Bound visibility to
32 executions, each history to 10,000 events and 16 MiB, all histories to 64 MiB
and the check to 45 seconds. Recheck the execution inventory and history lengths
after replay. Failed,
incomplete, changing or unavailable evidence defers; no workflow commands or
activities may be sent. Compare the committed old patch registry with the target:
only its AgentExecutionWorkflow section may differ; other workflow sections and
top-level metadata must match. Bound both registry inputs to 64 KiB.
Other workflow-source changes still require separate
qualification. Repeat this read-only check during the final idle preflight.
Preserve existing signing material through the supported configuration path;
do not generate replacement credentials during adoption. The executor revision
assertion must match the target actually started. Main-CI recovery configuration
remains a separate action after verified adoption.

The generation manager records this target before closing admission. A pending
transition owns the update journal: ordinary snapshot, update and recovery paths
must defer rather than select another target or restart the editing checkout.
Use the existing unchanged 120-second exclusive SDK protocol for the complete
old cohort. Revalidate target source after acknowledgement and before recording
stop intent. Busy, changing or unknown observations defer before signals.

Determine GoodJob liveness from native advisory claims and process ownership.
Keep active and unknown row owners blocking, including claims that precede a
perform timestamp. Retained interrupted history and natively inactive owners
remain available for ordinary recovery. Preserve histories, attempt counts and
scheduling inputs during the read-only check.

The coordinator holds the workspace update lock while it reads or advances
the private protocol 1 journal. It calls the Ruby maintenance controller for
drain and revalidates the bound source inside the acknowledgement block.
Launch planning returns an explicit command without executing it. Recovery
uses the recorded target, verifies the observed boots and records retirement
evidence before releasing the four launch gates under the shared pool lock.
For an existing protocol 1 launch file, the coordinator renders the recorded
plan with both Python and Ruby shell quoting. It accepts only an exact match
and preserves the existing file. New plans use Ruby quoting.

The executor delegates process discovery to `bin/lib/dev_executor_supervisor.rb`.
It uses the worker controller's bounded process inventory and verifies primary
ownership through `bin/lib/dev_executor_primary.rb`. The target must have a
detached Overmind process that owns its socket and a complete live service
inventory. The handoff journal retains process identities across recovery.
Before release, the supervisor resolves each Temporal role to its worker
descendant and compares the PID and start time with that role's readiness
record. A matching worker outside the assigned process tree cannot establish
ownership.

An absent editing-checkout Overmind socket, including a command failure normalized
by the generation manager, may use an orphaned primary tmux
binding only after bounded discovery proves one user-owned server and its exact
service pane chains, with no live primary Overmind or unknown panes. Bind PID
start times, socket label and pane identities before maintenance. Capture that
server and all owned descendants for absence verification. Target health still
requires a real healthy Overmind supervisor; orphan discovery never authorizes
new target readiness or automatic signals.

A recorded generation may retain a live primary controller after its control
socket pathname disappears. Recovery must bind that exact controller through
the recorded source, primary Procfile, kernel socket ownership and its tmux
client label. Capture the controller and every selected service descendant;
preserve the separate SDK supervisor. Unknown owners still defer before signals.
Both supervisors are recognized by their complete launch arguments, so a
changed or additional option makes the owner unknown rather than acceptable.
Supported profiles include the recorded primary’s fixed 45-second launch options
and both the canonical SDK `Procfile` and legacy `Procfile.startup` names.

After exact old worker absence, the operator stops the remaining old supervisor
services through their normal interface and starts the accepted checkout through
the supported detached bootstrap. The new target uses its own private launch
and readiness paths; retired editing-checkout fences remain closed. Target
admission stays closed until the complete intended target cohort is verified.
The operation preserves service, queue, profile, database and shared-pool
identities and never changes task attempts, deadlines or resource allowances.
The coordinator does not pause project scheduling or provide a pause lease or
restoration timer. Natural idle observations are sufficient and a busy cohort
defers. The supported optional producer drain is the bounded GoodJob cron
window (`bin/dev-producer-window`, DEVELOPMENT-ENVIRONMENT-UPDATE-026). The
Ruby controller uses the worker admission lock, private journal and process
identity helpers. It
captures an exact per-key enabled baseline including explicit enabled-array
membership and a non-secret fingerprint of the actual GoodJob database connection.
Pause and restoration verify that fingerprint inside their transaction before
changing entries and return it in their completion receipt. A mismatch leaves
the journal active and both databases untouched. Bounded mutation payloads use
stdin so every admitted inventory can be restored without argv size limits.
The window pauses the currently enabled cron
entries except retained critical producers through the public `CronEntry`
API, and restores exactly the owned baseline through a detached controller no
later than a fixed deadline recorded at open. Status validates the recorded
controller process identity and reports a lost controller instead of claiming
a bounded active window. GoodJob consults those per-key
override arrays on every firing, independently of its queue-pause setting, so
a paused producer stops dispatching without touching queue pauses, in-flight
jobs, containers or worker processes; a default-disabled entry is paused only
through its enabled-array membership. The window covers the scheduled cron
dispatch path only: it does not close central admission, agent-run refills or
already-executing work, so drain completion still requires the coordinator's
idle preflight. Without this tool, wait for idle or defer; do not improvise
unbounded pauses or leave scheduling paused for this transition.

Completion requires fresh target PID/start-time identities, clean target source,
matching executor assertions, expected service and capacity identities, a durable
healthy supervisor, web health and loaded GoodJob identity. Web identity uses
supervisor ancestry, source pins and ownership of the IPv4 health listener;
Puma's mutable process title is not an identity boundary. If Ruby erases the
kernel environment while expanding that title, retain source provenance through
the exact pinned `bin/dev-web` parent and stable user-owned Ruby child in the
target directory. A nonempty unpinned environment or unrelated parent still
defers; listener ownership remains mandatory. Only then archive
the old managed ownership with its retirement evidence and identify the accepted
checkout as the operating workspace. Retain an explicit retirement marker in the
editing checkout's generation file so older bootstrap and update scripts also
refuse to revive it. A partial target or failed boot remains
incomplete, retaining the exact target and persistent fences. Recovery verifies
existing launch and stop intent before proceeding; it neither repeats uncertain
signals nor silently restores a preview runtime.

The operator retains the source, environment, phase outcomes and remaining
limitations. Fixture verification covers target/source drift, busy deferral,
controller loss, boot failure, exact target completion, preview preservation
and the bounded producer window's pause, restoration and deferral contracts.
Live acceptance must separately verify the actual all-role transition; fixtures
alone do not establish operating adoption.

After bootstrap, an intentional editing-checkout update may invalidate the
preservation signature without changing the accepted operating target. Capture
a fresh backup and signature, then explicitly pass `--preservation-signature`
with `--mode finish`. The coordinator retains the prepared signature and records
the acknowledged current signature only after verifying unchanged shared
dependencies/configuration, exact old process absence, healthy target identities
and no source race. Default completion still rejects editing drift; this option
cannot prepare, stop, relaunch or select another target.

### Operator sequence

Run `ruby bin/lib/dev_executor_handoff.rb` from the reviewed checkout with `--workspace`
pointing at the editing checkout. Its own source may come from a separate
reviewed checkout; do not copy it over editing work. Use the operating environment
and explicitly retain `PAID_DEVELOPMENT_DATABASE` and
`PAID_DEVELOPMENT_CABLE_DATABASE`. The target must have matching frozen Ruby and
JavaScript dependencies already available. Preparation does not install them.

1. Preserve the editing checkout's HEAD, index, working changes and notes with a
   manifest and backup. Select a clean accepted-main worktree. Retain an
   owner-only (`0600`) JSON evidence file with `source_sha` and `verified_runs`,
   each containing `id`, `path` and `run_attempt`. The coordinator independently checks the current
   GitHub run attempts, required successful jobs and policy freshness bound.
2. Invoke `--mode prepare --target-workspace TARGET --revision SHA --readiness
   TARGET/tmp/executor-ready --verification EVIDENCE`. This binds operating
   configuration and reserves all four target SDK launch paths. A failed
   preparation is not permission to start workers.
3. Preserve existing active work and wait for AgentRuns and executing GoodJobs
   to become idle, then invoke `--mode drain`. A bounded producer window
   (`bin/dev-producer-window --mode open --deadline 1800`) may pause the
   scheduled cron producers while waiting; the coordinator neither opens nor
   restores that window, and the window does not replace the idle preflight.
   This uses the existing 120-second protocol. A busy or failed attempt requires
   inspection of its recorded phase; never widen the timeout or force signals.
4. After exact old SDK absence, stop the remaining old supervisor through its
   normal graceful interface. Prove every recorded original process absent.
   Invoke `--mode launch-plan`; it refuses live originals and returns the exact
   detached bootstrap argv, working directory, safe environment additions and
   inherited variables to unset. Retain fresh resource admission for this cold
   start and preserve normal scheduling priority and CPU affinity.
5. Execute that plan once through the normal supported `bin/dev --detach`
   interface. A successful launcher exit alone is insufficient. Invoke `--mode
   finish` only after the target is ready; this verifies actual boots and source,
   loaded job identity, kernel ownership of the supervisor control socket,
   target-owned web health and unchanged service and capacity identities before
   releasing its target SDK requests. If a producer window was separately
   opened, restore only its owned pauses through `bin/dev-producer-window
   --mode release` or its detached expiry restoration.

All commands after preparation use only `--workspace` and `--mode`; supplying a
different target is rejected. `--mode recover` inspects the same recorded target
and never launches another bootstrap. For an uncertain bootstrap outcome, inspect
the existing target processes before taking any further action. A stopped target
may receive the same launch plan only after proving no previous launch remains.
Before stop intent, `--mode abort` requires unchanged original workers and safely
aborted old admission before removing owned target requests. After stop intent,
keep admission closed and recover the exact recorded transition. Never delete
journals, reopen retired editing-checkout gates or restore previews as fallback.

## Review dependency prewarming

A periodic prewarm uses review preparation admission for the project's current
verified default-branch revision. It shares build ownership and fingerprint
deduplication across optional preparation requests. Unknown branch identity fails
visibly; prewarming never substitutes an old build revision, gates reviewer
execution or blocks update completion. Recovery never re-enables a disabled
automatic prepared-image flag.
