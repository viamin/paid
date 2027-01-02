# Rolling local Temporal workers

This is a local development handoff for the poll and agent workers. It does
not restart web or GoodJob, migrate the database, change workflow routing,
raise concurrency, or move an active CLI into another process. Track delivery
and live acceptance in [#5920](https://github.com/viamin/paid/issues/5920).

## Integrated updates

`bin/dev-update --full` and Paid's automatic updates attempt rolling handoff
for compatible changes. The manager prepares separate immutable worktrees,
checks bootstrap memory and database connection headroom, starts standby
workers and reuses the admission protocol below. It checks cumulative changes
from the loaded revisions, including changes outside the triggering PR.

A pending update exits 2: replacement workers serve new tasks while the old
workers finish. Run `bin/dev-update --recover` to continue the same pinned
handoff. The primary checkout, web and GoodJob update after old workers retire.
Concurrent requests serialize; a later update first finishes the existing
handoff. An uncertain launch is not repeated automatically; inspect the
recorded supervisor and standby processes before recovery. Generation source and journals remain under
`tmp/dev-worker-generations` for diagnosis.

One new reversible column-comment migration with a matching comment-only
schema diff can roll from a managed checkout. The updater applies that
version from the immutable replacement before starting its workers.
For other new migrations on clean managed main, Paid drains workers and stops
web and GoodJob before advancing the checkout and migrating. The replacement
waits for both services to adopt the target. Use `bin/dev-update --recover`
to resume a pending migration update.
Use `bin/dev-update --drained` for incompatible changes such as
workflow changes, dependencies, configuration or worker infrastructure.
Managed workers must finish their admitted tasks before the full update runs.
Use `bin/dev-update --rollback` to reverse an unfinished handoff before
retirement. A dirty primary checkout is preserved; use the local snapshot path below to
admit its effective source without committing main.

Legacy workers and an initial supervisor that cannot tolerate worker retirement
require the ordinary drained bootstrap first. A capable mutable cohort can use
the snapshot path's initial SDK drain and worker-only retirement.
Updated `bin/dev` starts the primary supervisor with Temporal workers allowed
to retire independently. Once generations are managed, direct `bin/dev`
refuses to restart them; use the updater's recovery or drained modes.

The explicit two-generation commands below remain available for operator-led
acceptance. Keep their state separate from updater-owned generations.

## First adoption

Workers started before shared-slot support need one ordinary drained update.
Their readiness metadata lacks `admission.slot_pool`; the rolling command
refuses that legacy cohort. Do not remove that guard or interrupt active
Docker execs to bootstrap the feature.

Configure an absolute, private directory shared by all subsequent generations:

```sh
export PAID_WORKER_SLOT_POOL_DIRECTORY="$HOME/.local/share/paid/worker-slot-pools"
install -d -m 700 "$PAID_WORKER_SLOT_POOL_DIRECTORY"
```

Keep this path and the worker concurrency/poller settings unchanged between
generations. Changing a stored pool capacity requires every generation to
finish and stop first. Never delete lease or capacity files while workers run.

Without an override, the default directory is scoped to the workspace and
container boot. All SDK generations within that boot share it; restarting the
host or container selects a fresh directory instead of stale inode metadata.
Adopting this layout requires a drained update, or the same explicit directory
for both overlapping generations. Never change pool paths while workers own work.

Explicit directories remain persistent. If a restart remaps their inode identities,
startup refuses them. Stop every generation, verify every configuration and lease
file can be locked exclusively, then archive the whole quiescent directory and
create a private empty replacement. Preserve the original files and evidence;
do not reset a live pool or relax its identity checks.

## Prepare a replacement

1. Prepare a separate clean checkout of the tested replacement commit and
   install its locked dependencies. Keep that checkout unchanged for the
   entire lifetime of its workers. Do not point a running generation at a
   mutable source symlink.
2. Confirm workflow replay compatibility. Ordinary compatible activity fixes
   can overlap; workflow command changes need the existing patch/replay
   procedure. `--compatible-workflows` records the operator's decision; it
   does not perform replay verification.
3. Check physical memory/CPU and PostgreSQL connection headroom for two extra
   Rails worker processes, including cold boot. Keep the control-plane
   reserve. Shared task slots bound execution, not process boot memory or
   database pool sizes. If that headroom is unavailable, use a drained update.
4. Supply the same operating configuration and secrets through your existing
   environment setup. Set `PAID_DEVELOPMENT_DATABASE` and
   `PAID_DEVELOPMENT_CABLE_DATABASE` explicitly for linked worktrees, or use
   their operating database URLs. Do not run `bin/setup` against a live
   operating database as part of this handoff. Both generations must resolve
   identical database endpoints, Temporal namespace and task queues.

Create a private generation directory outside either source checkout. Replace
`/absolute/path/to/replacement` below with the prepared checkout. Use a new
generation directory for each update. Use the actual readiness directories;
copying their JSON files does not copy worker ownership:

```sh
export PAID_GENERATION_DIRECTORY="$HOME/.local/share/paid/worker-generations/next"
export PAID_REPLACEMENT_CHECKOUT=/absolute/path/to/replacement
install -d -m 700 "$PAID_GENERATION_DIRECTORY"
cat > "$PAID_GENERATION_DIRECTORY/Procfile" <<'PROCFILE'
worker_poll: PAID_WORKER_STANDBY=1 TEMPORAL_WORKER_MODE=poll WORKER_READINESS_FILE="$PAID_GENERATION_DIRECTORY/paid-worker-ready-temporal_worker-poll" TEMPORAL_PROMETHEUS_BIND_ADDRESS=127.0.0.1:0 bin/dev-temporal-worker --mode=poll
worker_agent: PAID_WORKER_STANDBY=1 TEMPORAL_WORKER_MODE=agent WORKER_READINESS_FILE="$PAID_GENERATION_DIRECTORY/paid-worker-ready-temporal_worker-agent" TEMPORAL_PROMETHEUS_BIND_ADDRESS=127.0.0.1:0 bin/dev-temporal-worker --mode=agent
PROCFILE

overmind start --daemonize --any-can-die --timeout 45 \
  --root "$PAID_REPLACEMENT_CHECKOUT" \
  --procfile "$PAID_GENERATION_DIRECTORY/Procfile" \
  --socket "$PAID_GENERATION_DIRECTORY/overmind.sock"
```

The replacement creates its own standby fence before polling. Wait for both
readiness files. Startup failure leaves the old generation accepting work.
Do not delete standby requests manually or enable automatic restart of retired
workers. The supervisor keeps normal crash diagnostics and process ownership.

## Hand off

For the initial Overmind cohort, old readiness files normally live in `/tmp`.
For later updates, use the previous generation directory instead. From the
checkout containing the rolling command, run:

```sh
bin/dev-roll-workers \
  --old-readiness-directory /tmp \
  --new-readiness-directory "$PAID_GENERATION_DIRECTORY" \
  --state-directory "$HOME/.local/share/paid/worker-handoffs/next" \
  --compatible-workflows
```

The command verifies live process identities, source, resolved service identity
and matching shared budgets before fencing old admission and opening the new
workers. It sends TERM only after the SDK has released every old admission
permit. Active agent executions keep their original processes and deadlines.

Exit 0 with `complete` means both old process instances exited. Exit 2 with
`draining` or `retiring` means the handoff is pending: the replacement serves
new tasks while the old generation finishes. Repeat the same command with the
same directories to continue. The observation window is at most 120 seconds;
it does not limit or cancel an agent run. Exit 1 is a deferred safety check;
inspect the reason and private `handoff.json` before proceeding. Validation
failure after handoff begins also fences replacement admission until the
recorded state is repaired or rolled back. Retired
request files deliberately remain fenced to prevent an old supervisor from
silently readmitting work. Pool and gate identities also reject files replaced
by cleanup or copied from another generation; repair them only after the
affected generations have safely stopped.

A replaced victim admission gate also leaves the handoff pending at exit 2.
The old generation stays fenced and alive, `handoff.json` records
`retirement_blocker: admission_gate_changed`, and the replacement keeps serving
once the controller revalidates both generations, both sources, the shared pool
manifests and the owned fences. Retirement then completes only when complete
kernel lock evidence shows no victim descriptor retains a shared admission
lock; restoring the original gate file instead clears the recorded blocker and
resumes the ordinary drain. The controller never rebinds a gate identity and
never signals a fenced worker. Any other validation failure fences both
generations again.

A `retiring` result does not authorize another termination signal. The journal
records signal intent before sending TERM: a repeated TERM would trigger the
worker's force-exit branch. If retirement remains pending beyond the normal
shutdown grace period, inspect the recorded process and supervisor logs. A
controller crash between recording intent and sending the signal leaves that
intent uncertain; the command deliberately does not resend it blindly.

If the command exits or the terminal closes, the durable fences and journal
remain. Repeat the command; do not remove them to manufacture success. Keep
both source checkouts and dependency caches until the old cohort is retired.
The shared pool retains `rolling-handoff.json` until completion or rollback.
Finish that recorded handoff before starting another; a second update could
otherwise retire the replacement that the first update needs for recovery.
Do not delete the pool owner record to bypass this check.
Do not mix these manually prepared generations with updater-owned generations.
The updater manages only the generations recorded in its own journal; direct
`bin/dev` cannot manage either handoff.

## Roll back before retirement

Repeat the handoff command with `--rollback`. This fences the replacement,
waits for its admitted work, then stops it and reopens the original workers.
A timeout keeps both generations recoverable; repeat the rollback command.
Once retirement started, finish the handoff and roll the previous compatible
code forward as a new generation instead of reviving retired process IDs.

Verify application health and each role's boot/source identity after adoption.
A successful Temporal handoff alone is not evidence that web or GoodJob loaded
the same code. Record the actual revision, environment, completed checks and
any missing live acceptance in the tracking issue before closing it by PR.

## Local fixes without changing main

Run `bin/dev-update --snapshot` to freeze the current effective local source.
It creates a private local Git branch/worktree using normal hooks and preserves
the primary HEAD, staging state and edits. An explicit snapshot freezes only the local tree, including when main is
behind origin/main; it does not claim upstream adoption. Ignored operating configuration is supplied separately.
Secret-looking untracked paths, symlink edits, conflicts and source races defer
before admission. The snapshot path runs no setup or database pruning.

First conversion boots a standby, verifies service and shared-slot identities,
then waits for SDK quiescence and retires only the primary Temporal workers.
Web and GoodJob remain running. Initial conversion uses forward recovery through
`bin/dev-update --recover`; uncertain signal intent needs inspection and is
never repeated. After conversion, compatible snapshots overlap through the
normal rolling protocol; `--rollback` remains available before retirement.

The snapshot commit remains local and is never merged into main. Later edits
are input to the next snapshot, even while an admitted handoff is pending.
An automatic upstream update on a clean managed checkout follows main through
the rolling handoff. With local snapshots enabled, a dirty checkout can adopt
compatible local changes once upstream is integrated. The watcher uses local
source and the local origin/main ref.

For dependency changes with an active local snapshot, integrate upstream on
clean main and prepare the frozen bundle and Yarn dependencies before running
`bin/dev-update --drained`. The primary web supervisor must be available.
The automatic updater and enabled watcher can also adopt this prepared
revision. The watcher checks the local origin/main ref without fetching.
Automatic updates defer when dependencies are missing.
The replacement waits for the old workers to exit before taking work. Resume
a pending handoff with `bin/dev-update --recover`. Workflow and
configuration changes require separate maintenance.

Untracked session notes and auto-pick working reports stay in the primary
checkout. Snapshot receipts list these exclusions; tracked docs and new source
are still captured with normal hooks.

### Adopt a compatible committed fix while preserving other edits

If another pending local change prevents a full snapshot, prepare a clean feature
branch and commit only the reviewed compatible fixes with normal hooks. The
updater requires the primary checkout to be on `main`, and this scenario leaves
that checkout dirty, so make the commit in a separate worktree instead of in the
primary checkout.

The branch must descend from the active worker snapshot commit and from the
current primary HEAD. The active worker snapshot commit is the `target` recorded
in `tmp/dev-worker-generations/current.json`; `git branch --contains` locates the
local snapshot branch holding it. The primary HEAD is `git rev-parse HEAD` in the
primary checkout. A branch that misses either commit defers, because the
replacement workers would otherwise run source that the primary web and GoodJob
processes do not run.

Then run `bin/dev-update --snapshot-revision COMMIT_SHA` using its full SHA.
This path requires an existing immutable local generation and retains all
rolling safety checks. It preserves unrelated primary edits and records their
exclusion, so it does not certify that every local change is running. A pinned
request defers while the recorded generation is still bootstrapping or in
drained maintenance; finish that recorded work first. Resume an interrupted
handoff with `bin/dev-update --recover`; the recorded target remains pinned.
