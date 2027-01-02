---
parent: PAID
prefix: CONTAINER-RUNTIME
---

# Low-Level Design: Container Runtime

> Companion to [`docs/high-level-design.md`](../../high-level-design.md) and
> implemented container RDRs [RDR-004](../../rdrs/RDR-004-container-isolation.md),
> [RDR-019](../../rdrs/RDR-019-remote-container-execution.md),
> [RDR-020](../../rdrs/RDR-020-service-container-architecture.md),
> [RDR-043](../../rdrs/RDR-043-zero-config-docker-capacity-autoscaling.md), and
> [RDR-048](../../rdrs/RDR-048-multi-host-docker-backend-support.md), and
> [RDR-057](../../rdrs/RDR-057-remote-execution-data-contract.md), and
> [RDR-062](../../rdrs/RDR-062-execution-network-policy-intent.md). This
> segment also records the still-shipped legacy residue from superseded
> [RDR-005](../../rdrs/RDR-005-git-worktree-management.md).

## Purpose

The restricted firewall uses a private lock directory on the container's
temporary filesystem. The agent image must supply readable script helpers
even when the build context uses restrictive permissions. A QNAP image may
select legacy iptables when the host kernel lacks nftables support.

For Codex API-key runs, the Paid proxy is a named HTTP Responses provider.
The provider reads the run-scoped proxy credential and the current runner ID
from the execution environment. Fallback can change the runner without
rebuilding the container. The provider table has one owner, so the
agent-image contract check reads the same TOML the container receives.

Paid's container runtime is the shipped boundary between the control plane and
untrusted agent execution. The current model is no longer "host worktree bind
mounted into a local container for every run." Normal agent runs now use a
backend-selected Docker container, a per-run named workspace volume, and an
in-container clone, while multi-host placement, service-container routing, and
capacity admission all operate against the selected backend.

This segment captures the current runtime contract so brownfield LID coverage
matches the implementation rather than the older worktree-first design text.

## Runtime Contract

### API-runner default placement

Account Docker-host placement settings store an optional API-runner host in
`TenantSetting.api_runner_docker_host_identifier`. Owners and administrators can select an
enabled host belonging to the account. Dispatch reads this preference from the
database; it takes precedence over the legacy `API_RUNNER_CONTAINER_HOST`
deployment default and does not depend on a supervisor environment reload.
Subscription runners and unbound
internal work retain the shared registry default. Explicit and stored preferred
host choices take precedence. Invalid host identifiers fail configuration rather
than silently selecting another backend.
Issue analysis uses the standalone text executor's shared default backend.
Coding-run API defaults do not constrain its runner; remote hardware cannot
supply spare capacity for an executor that runs locally. Enhancement remains a
containerized coding run and uses ordinary default and fallback placement.

When this setting is enabled, queue dispatch resolves an unbound coding runner
before selecting a host and evaluating host-scoped admission. Every goal
resolves its runner in that step, so an unbound enhancement is placed on the
API default when its resolved runner is API-key authenticated. Execution
controls still precede runner binding. Where fallback is allowed, preflight
rerouting re-enters placement with the newly resolved runner; provider names do
not determine authentication type.
Existing running ownership is unchanged, and compatibility, capacity, fallback,
rate, spend and quota checks remain authoritative.

Unclaimed API-default coding work without an explicit runner restriction retains
automatic runner fallback. Host selection is recomputed for each candidate
runner and disables host fallback for the API default without persisting a
strict runner restriction. Only successful dispatch claims snapshot the admitted
API runner as selected-only and its host as a stored
preference with fallback disabled. This keeps subscription auth out of remote
provisioning after admission. Other runs retain their existing fallback policy.
The observed API placement decision is carried through admission; subsequent
configuration changes apply to later dispatches. A known existing container
stays on its recorded host without fallback even if the API default is removed.
Lightweight goals are exempt from that snapshot and keep automatic runner and
host fallback.

### Hardware concurrency and policy quotas

[RDR-083](../../rdrs/RDR-083-host-scoped-hardware-concurrency.md) separates
hardware admission from cross-host quotas. User manual concurrency and project
parallelism count only capacity-inflight work attributed to the selected backend.
A backend's declared host identifiers share one capacity bucket. Recorded host
wins over planned host; legacy rows without either remain in the local bucket.
Owner and project counts retain tenant and orphaned-owner rules. Dependency
preparation reservations consume the host where they execute, including queued
builds and failed builds whose physical resources remain unreconciled.

Tenant-imposed owner concurrency, account create-PR limits, deployment limits,
requested-resource budgets, rate limits, and spend checks retain their current
policy scopes. Compare host counts to hardware limits and cross-host counts to
policy limits independently. Admission evidence names both scopes and their
counts. Fairness ordering continues using cross-host workload counts.

Resolve a target host before evaluating hardware admission. Queue dispatch uses
its selected candidate; existing advisory and Temporal checks use explicit or
preferred selection when supplied and the configured default otherwise. Absence
of placement never disables hardware checks: resolve the host before looking up
its configured concurrency ceiling. Remote physical observations must
come from the selected backend; local capacity is not evidence of remote space.
At fresh child creation, validate the admitted host against the actual resolved
runner using the existing `Containers::ResolveHostForRun` subscription-auth
eligibility, including task-level runner overrides. Reject an incompatible host
before inserting a claimed run; do not silently substitute an unadmitted host.
Creation retries reuse existing ownership without reinterpreting a later input
as permission to move its resource. API-only planning does not inherit an unused
CLI runner's credential restriction. The current registered flag snapshot does
not enable the legacy feature-orchestration branch; enabling that containerized
branch later requires runner-aware placement at its own admission boundary.

Fresh workflow children retain the admitted host as planned metadata at creation,
with resource ownership unset; retrying creation preserves an existing run.
Before a fresh execution-runner provision, retain an explicit admitted host as
planned-host metadata. The runner resolves its backend from that reservation;
the ownership column remains unset until a real resource is created or claimed.
Persisting the plan must retain unrelated metadata and current workspace affinity.

Queue capacity policy is evaluated and cached per candidate backend, lazily for
automatic concurrency. Memory exhaustion and sampling-budget failures deny only
that backend, including during manual fallback. Automatic-mode downgrades also
apply only to the measured backend and retain that backend's sampled memory
ceiling; a policy lookup failure uses manual limits.

Host-local user/project/memory denials exclude only work constrained to that
saturated host. Other hosts remain eligible in the same bounded scheduler pass.
Global policy denials may still exclude their full owner, account, or deployment
scope. Preserve atomic admission/reservation under the existing scheduler lock.
Settings and queue explanations identify per-host hardware limits separately
from policy quotas. CONTAINER-RUNTIME-073 through CONTAINER-RUNTIME-075 own
these claims; broader scheduler and operating verification remains required.

### Bounded Docker requests

Local and remote Docker calls with a remaining budget use it for Excon's total
request timeout and connect, read and write limits, with retries disabled.
Excon otherwise retains separate 60-second phase defaults, which can reject a
longer admitted request before its total deadline. Scoped options preserve TLS
and connection settings; temporary container connections are restored even when
the request fails. Calls without a budget retain their original options. The
caller still owns its monotonic operation deadline; transport configuration
does not renew an execution allowance or a spent preparation attempt.
Explicit stop grace, including zero, reaches Docker's daemon-side `t` query
through the pinned SDK's string-keyed timeout option. Stop grace remains
separate from the remaining HTTP budget; an omitted grace preserves the
daemon default.

### Interrupted agent execution

An upgraded Docker exec stream can reset while its command is still running.
Inspect the same exec over a fresh connection with a short, bounded request.
Only the exec identity, elapsed time since output and execution state are
needed for diagnosis. A completed command can still have missing output.
For remote agent commands using framed stdin, Paid first uploads the exact
input to a private file on the container's temporary filesystem. A detached
supervisor unlinks the input before launching the agent and records stdout
and stderr in bounded private files. Detachment keeps the command independent
of the lifetime of an HTTP connection. Paid reads output over short-lived
connections, checking the original exec until Docker reports a terminal
status. Once terminal, use that state to drain both files. Check their final
lengths against the supervisor's completion record and preserve split UTF-8
characters across reads. Only confirmed bytes advance the read offsets.
If creation fails before a start request, remove the staged input within
the remaining budget. Distinguish a full output buffer from a lost stream.
The temporary files
belong to that execution and expire with the container.
For each failed read, record the operation, attempt and error class. Keep
the reader's exit status distinct from the agent's exit status. An unknown
Docker state, missing output or expired deadline can prevent recovery even
when the connection is healthy. Use the recorded operation to explain the
interruption in the Inbox. Exclude exception messages and command data.
An intentional stop for an abort or watchdog timeout retains its original
classification even if the stop interrupts the reader. Keep the specific
Inbox explanation when queue admission rechecks preserved work. Retry
resolves the notice. The interruption record blocks blind replacement even
if workspace retention is unavailable.
If recovery cannot establish a complete result, preserve the original
workspace for inspection and stop automatic activity replay. The operator
can inspect the run before authorizing a fresh attempt.

### Isolation and workspace provisioning

Docker isolation settings belong in `HostConfig`: a read-only root filesystem,
all capabilities dropped except `NET_RAW`, and `no-new-privileges`. The agent
continues to run as its configured non-root user. Runtime inspection, rather
than the presence of keys in a create request, establishes these settings.
Pi uses a private 64 MiB tmpfs at `~/.pi` so its request-scoped
`agent/auth.json` and supporting files can be created under the read-only home.
OMP home state (`~/.omp`) uses a bounded 256 MiB tmpfs, alongside its existing
XDG config and data mounts. Batched and fallback setup establish agent ownership
before CLI execution.
Set `CLAUDE_CONFIG_DIR=/home/agent/.claude` so Claude's global configuration,
including atomic replacement files, shares its private writable tmpfs. Keep the
rest of the home directory and root filesystem read-only.

Ownership initialization, credential-directory preparation, report-only sealing,
and firewall installation are trusted control-plane setup operations. They use
bounded root execs with temporary privileges, absolute trusted executables, and
an environment rebuilt from a fresh inspection with inherited values cleared.
Setup executes image-owned tools and fixed control-plane commands, never checkout
programs. Agent commands never receive these exec options. Setup failures remain explicit;
an unavailable or failed restricted remote firewall prevents execution even when
the control plane runs in development. Explicit subscription and direct-outbound
network intents retain their existing behavior.

CodeGraph is an optional setup integration. Its automatic installer uses each
detected agent's bounded writable config path. For Claude, the image pin must
honor `CLAUDE_CONFIG_DIR` so global MCP configuration is written in the private
Claude tmpfs rather than to a sibling file under the read-only home directory.
The bounded image smoke test runs the production automatic install command under
the runtime isolation contract and inspects the generated Claude MCP entry.
Failure remains a warning from `Containers::TokenOptimization`; it does not
block ordinary coding or other tool integrations.

`Containers::Provision` owns the normal agent-run container lifecycle. It:

- validates backend compatibility before provisioning,
- creates or reuses the backend-selected Docker network,
- uses a per-run named Docker volume (`paid-workspace-<agent_run_id>`) when
  `worktree_path` is blank so the repo clone happens inside the container,
- seeds runner credentials and applies network restrictions after start, and
- records the backend-owned `container_host` only from the created container.

New ordinary containers default Bundler dependencies and Cargo registry/cache state to
the workspace's Git-excluded `.bundle/` directory, on the existing per-run
disk-backed storage. Native dependency builds must not compete with transient
files for the bounded `/tmp` tmpfs. Prepared review images retain their verified
Bundler path. This changes new container environments without requiring an image
rebuild; existing containers retain their original paths.
Execution preserves the dependency paths configured on an ordinary container,
including after reconnection or pool acquisition. Maintenance and layered
verification audits instead keep writable dependency state under `/tmp/.bundle/`
because Paid seals their entire checkout read-only before execution. This
exception retains the bounded temporary-storage limit for those report-only runs.

For Codex exec commands, the container boundary closes stdin to prevent the
CLI from waiting for input. The wrapper forwards the planned command as
separate arguments, preserving large prompts and shell-wrapper arguments
without expanding them into a single shell script argument.

An explicit `worktree_path` is still accepted as a legacy compatibility input
for bind-mount and maintenance flows, but host-created worktrees are no longer
the default execution workspace for normal agent runs.

Execution preparation may temporarily replace provider settings in an agent
checkout. Its snapshots live in a private container-temporary directory rather
than beside the target, and the runtime adds a run-local Git exclusion for the
temporary target. If the target was tracked, the runtime also marks that index
entry assume-unchanged for the preparation lifetime. This prevents ordinary
agent `git add`/commit/push operations from publishing Paid's generated
settings or their backups while retaining the original file bytes, mode, and
symlink target for restoration. Cleanup restores the original target first,
then removes the run-local Git protection; restoration failures remain explicit
execution-preparation cleanup failures.

The protection applies to any target that physically resolves inside the
checkout, including relative paths and paths through symlinked directories,
which are resolved to an absolute physical path before the checkout comparison.
Only a plain cached index entry may be flagged; skip-worktree, already-flagged,
or unmerged entries are recorded as unprotected and left untouched, so an
unmerged or otherwise non-plain entry never fails preparation. The Git undo
state is recorded before the exclusion entry is appended, and the append keeps
the marker on its own line regardless of the exclude file's trailing byte, so
a partially applied exclusion always stays restorable and never corrupts the
user's last rule. Cleanup undoes the flag only for a recorded cached entry that
still carries it — a target renamed during execution is left alone rather than
failing the restore — and exclusion removal and flag restoration are
independent steps: either failing records an explicit cleanup failure instead
of short-circuiting the other, and an exclusion append that never completed
needs no rewrite. A multi-step preparation runs every step's restore even when
an earlier step's cleanup failed; only the first error is surfaced.

Applying a preparation write is transactional. The materialize script can fail
after it already replaced the target or applied part of the Git protection
(for example, a read-only `info/exclude` failing the exclusion append after the
snapshot removed the original). Because the failed write never reaches the
caller's accumulated cleanup steps, the runtime rolls the partial write back
itself before re-raising: the original target is restored from the snapshot,
partially applied exclusion entries and index flags are removed, and the
snapshot state directory is deleted. An unknown snapshot state means the script
failed before mutating anything, so the rollback treats it as a no-op rather
than a restore failure. A rollback that cannot restore invalidates the
container — its preparation state cannot be trusted for reuse — without
replacing the original preparation failure, including when the rollback exec
itself fails at the connection level.

### Host selection and lifecycle routing

`Containers::ResolveHostForRun` converts explicit or preferred host choices
into run attributes. Restricted/proxy runs consider hosts whose primary
`paid_agent` network is ready; unrestricted subscription-auth and
direct-outbound runs additionally require the `paid_internal` infra network.
`Containers::BackendScheduler` then filters candidate hosts by compatibility
and readiness, with optional first-healthy or capacity-aware fallback.

In multi-host mode, `container_host` is intentionally not treated as an eager
claim-time placement field. During the queue claim window, the admitted host is
stored in `external_metadata["planned_container_host"]`, and the real
`container_host` is persisted only once a backend creates or claims a concrete
resource.

`AgentRun.capacity_inflight_for_host` and `AgentRun#workspace_volume_host` mirror
that rule. A labeled container can appear in Docker while setup is still
running. The orphan sweep uses the same host-scoped active-run query as
admission to protect it on the planned backend until Paid records ownership.
Once recorded, the actual host takes precedence so stale containers on other
hosts remain eligible for cleanup. The sweep logs the host and run ID when
removing an orphan.

Remote volume deletion explicitly uses the owning backend connection; a Docker
volume handle alone does not select the deletion daemon. A missing volume on
another daemon is not evidence of cleanup. Workspace janitors preserve queued,
running, paused, rate-limited and recovery-waiting owners, plus unexpired
diagnostic retention. Recorded host ownership takes precedence over planned
placement; unknown ownership remains protected for unfinished work. Before
deleting a terminal run's volume, the janitor locks and rereads its owner and
holds that lock through deletion so a concurrent resume cannot lose its
workspace. The per-run janitor applies the same lifecycle guard. Cleanup uses
the existing workspace strategy to distinguish the persisted `/workspace`
container mount from host bind mounts. Mounted volumes retain Docker's in-use
protection.

Cancellation first asks Temporal to stop the workflow and then tears down its
execution environment. Because teardown clears persisted execution references
without taking over the lifecycle transition, `AgentRuns::Cancel` reloads the
run before it records cancellation. This keeps the terminal write compatible
with cleanup's in-memory assignments and observes any concurrent persisted
state; normal cancellation remains idempotent, and callers that already made a
terminal lifecycle decision may request cleanup without another status update.

Successful conditional cleanup marks only the persisted reference fields clean
on the current instance. Unrelated pending changes remain dirty, a concurrent
replacement's persisted references remain untouched, and existing telemetry
metadata remains readable. Credential provenance is managed by the
account-scoped credential lifecycle rather than the container cleanup path.

### Remote setup probes

Remote setup callback and dry-run probes retain their containers until Paid has
read the exit status, then explicitly remove them on success or failure. Only a
reported zero exit status verifies the step; a missing container or exit status
is a failure. Docker JSON error envelopes are reduced to their message text for
setup feedback and recorded failure details, while ordinary errors remain readable.
Setup helper feedback appears in the originating control section, with redirects
targeting that message so an operator submitting a lower-page action sees the
result. Messages use accessible success/error roles and escape external text.
Callback checks use `/up` when given a base URL and preserve explicit health
paths. They require HTTP 200 within a bounded request rather than testing the
UI root or accepting a login redirect. Network creation is repeatable and still
rejects an incompatible existing network. Operations links expose the host
inventory on desktop and mobile; setup controls have associated labels.
One-time server keys are excluded from Turbo history snapshots so browser Back
cannot redisplay them after leaving the response.

### Service-container orchestration

PostgreSQL service bootstrap credentials remain with provisioning. Agent
application connections use a separate role for each isolated run database,
with `NOSUPERUSER NOBYPASSRLS CREATEDB CREATEROLE`. The application role owns
the per-run database; test setup can create databases and restricted test roles
without bypassing tenant isolation. Its role name and password use separate,
versioned HMAC domains over the service identity and run database name using
the control plane's secret key. Role names are not predictable from public run
IDs, and public role names do not reveal password material. Credentials remain
stable across retries and distinct across run databases. The bootstrap password is
never injected into the agent application URL. Role setup must succeed before
the URL is returned. Existing database objects retain their ownership when a
previously provisioned database is reused; a fresh run provides a fresh schema.
Credential-bearing SQL and server errors are not logged. Cleanup drops the
per-run role after its database when PostgreSQL permits that drop, without
dropping any other database owned by the role.

`Containers::ServiceProvisioner` manages project service containers on the same
backend/network as the agent run. It records `service_container_ids` on the run
before startup so concurrent cleanup can count the run, reuses healthy running
containers when possible, generates per-service environment variables, and only
stops containers when no in-flight runs still reference them.
Reference counting follows recorded run IDs within the service's account,
including consumers whose project configuration link was subsequently removed.

The backend decision for service containers follows the selected run backend or
the persisted service-container host so reuse, metrics, reconciliation, and
cleanup stay routed to the daemon that actually owns the container.

A service already running on another host is not a reusable endpoint for the
selected run. Paid creates a host-scoped runtime record from the configured
service instead, retaining the source service and its consumers. Runtime
identity (`source_service_container_id`, `runtime_host`) survives stop/start;
`container_host` continues to record current Docker ownership. Runs reference
the actual runtime IDs for database isolation and cleanup. Runtime records use
opaque internal names, independent of configured service names. Declarations and
environment keys retain the configured service name. Configuration changes
require draining and recreating a differing runtime, rather than silently
replacing its stateful container.
Account teardown removes runtime children before configured services so the
source-deletion restriction does not block deleting the whole account.

Reconciliation treats a container image mismatch or an old PostgreSQL default
as observable configuration drift, not permission to replace a stateful
service. It logs the persisted requested image, current default where relevant,
and Docker-reported runtime image with instructions to drain consumers and
update/recreate the service through the normal lifecycle. In particular,
PostgreSQL service volumes are never silently replaced merely because a
source-level default pin advances.

Every service container is created with the same baseline capability controls
already applied to agent and chat containers (`CONTAINER-RUNTIME-040`):
`no-new-privileges` and all Linux capabilities dropped. `HARDENING_PROFILES`
maps known image families (matched by image-name substring, the same lookup
shape as `RESOURCE_LIMITS`) to whether the root filesystem stays read-only,
the runtime `User`, the Tmpfs mounts their documented writable paths need,
and the minimum capabilities their entrypoint needs back — e.g. Postgres's
official image publishes a `postgres` user, so its profile runs as
`postgres`, keeps the root filesystem read-only, mounts `PGDATA` and
`/var/run/postgresql` with `postgres` ownership, and adds back
`CHOWN`/`DAC_OVERRIDE`/`FOWNER`/`SETGID`/`SETUID`. Account admins can attach
per-service overrides under the reserved `PAID_SERVICE_HARDENING` key in
`ServiceContainer#env` to opt an allowlisted custom image into a read-only
root filesystem, extra Tmpfs mounts, a specific runtime user, or additional
capabilities. Images outside a known family and without that override keep a
writable root filesystem for compatibility with the existing
`allowed_service_images` contract while still running with
`no-new-privileges`, all capabilities dropped, no added capabilities, and the
image's default user preserved. This hardening is orthogonal to
`ServiceContainer#image_in_allowlist`, which remains the account-admin control
over which images may run at all.

### Capacity snapshots and admission

Failed-run diagnostic retention reserves the container and workspace volumes
for the existing bounded period before issuing a blocking Docker stop, so
concurrent janitors cannot delete diagnostic evidence during the stop. It
accepts only failed or retried runs and confirms the stopped state with a
fresh backend lookup before reporting success. A failed stop restores the
previous expiry only if this reservation still owns the recorded container and
expiry, then propagates to the workflow's retry/cleanup path. A retried activity
can finish an interrupted stop. Retention must not certify that a running
workload released its memory. Already-stopped containers are safe to retain
again. Operators can explicitly
restart an unexpired retained container on its recorded backend for debugging;
normal cleanup still removes it when retention expires. Retention does not
automatically restart any workload.

Failed `create_pr` executions reserve their named Docker workspace before timeout or
preparation-failure cleanup can remove it (#5287). Container teardown still stops
execution and removes the container; the reservation protects the workspace only,
using the existing diagnostic deadline and disk-pressure policy. Ordinary failed,
timeout, retried and auth-expired cleanup also reserves started coding work.
Reservation is bound to the recorded container, execution start and owning host.
Repeated cleanup does not extend the deadline for that execution. A later
authorized execution is a distinct reservation bound to its own start and
container. Pre-agent failures, successful runs
and cancellations do not create this reservation. An expired reservation is
eligible for normal cleanup rather than automatically renewed.

The run records the workspace identity, owning host, execution start, reason and
inspection-pending disposition. Retention does not prove that a commit or useful
changes exist. Recovery must inspect actual Git contents in isolation before
publication or continuation; no status, attempt allowance or acceptance changes.
Blind replacement and destructive fallback re-cloning remain held while this
execution has an active workspace reservation. Pre-agent fallback remains available.
Normal cleanup, runner cleanup and the no-container fallback respect the same
reservation. Janitors retain their existing deadline and ownership checks. A
workspace-only
reservation must not suppress retries to stop or remove a failed container.
Janitors that first discover a terminal run's existing workspace establish the
same reservation before deletion, including when its container reference is
already gone. For recorded terminal failures the period starts at completion,
so a late sweep does not revive historical retention. Actual volume identity
and recorded backend ownership remain
required; a missing volume does not create a reservation. Pool cleanup holds
the owner lock through its deletion decision. Explicit full diagnostic retention
protects the full container before stopping it and confirms promotion only after
a confirmed stop and a fresh claim-bound ownership check. Failed stops restore
only their own reservation and mode, without losing the pending-work guard or
extending its deadline.
Retained or superseded pool cleanup does not clear resource handles or mark the
resource pending deletion. Automatic cleanup defers for current running/claimed
owners or full diagnostic retention, and reports that deferral truthfully.

On the local backend, `docker start <container_id>` explicitly restarts a
retained container for diagnostics; it does not extend its retention expiry.
No delete or volume-removal command is needed to release retained workload
memory. Remote diagnostics must use the backend that owns `container_host`.

`Capacity::DockerSnapshot` is the per-backend Docker visibility layer for
runtime admission. It classifies visible Docker usage into four buckets:

- Paid control plane
- Paid agent containers
- Paid service containers
- other Docker workloads

Snapshots are cached briefly and are allowed to degrade conservatively when
Docker reads time out, sampling exceeds its shared budget, or cached data goes
stale.

Docker stats are external sampling input. A missing stats response, required
metric, or map, and a malformed required numeric metric, is an explicit
per-container sampling failure: capacity retains the
container's classification and count, records bounded degraded provenance, and
sets the available-memory budget to zero. It never substitutes zero measured
memory for an unavailable sample; measured zeros and optional unsupported
metrics remain valid observations. Docker API and Excon transport failures use
only exception types supplied by the pinned client libraries; unexpected
collection failures follow the same cached/degraded fallback without replacing
the original failure with rescue-time constant resolution.

A failed sample can be excluded when a separate inspection confirms that exact
container is absent or stopped. The inspection shares the existing sampling
deadline and list timeout; an unavailable or still-running state stays degraded.
The normal final inventory check still rejects newly started containers,
including an excluded container that restarts before that check.

For a local Unix-socket Docker daemon, Linux `MemAvailable` additionally caps
the sampled free-memory budget when `/proc/meminfo` reports the same total
memory as the daemon. This accounts for VM pressure outside Docker's container
usage counters. Missing or mismatched host readings leave the Docker-derived
budget intact; remote and Swarm backends never use the control plane's local
host readings. The existing spike reserve is applied after this cap.

`Capacity::RunAdmission` consumes those snapshots together with hard
host/user/project/create-PR ceilings. Auto mode may admit against Docker memory
budget when confidence is good, but degraded or missing snapshot paths fall
back conservatively, and sampling-budget exhaustion fails closed for that
admission pass.

Control-plane safety overhead and pending execution headroom are separate
quantities. A snapshot subtracts observed control-plane and service usage and
its bounded spike margin once. A scheduler-selected, authorized non-agent
execution may additionally hold a finite, host-scoped reservation for its
reviewed simultaneous peak. The reservation identifies its typed owner, backend
host, profile version, age, expiry and bounded defer reason. It is not a
per-host permanent six-GiB setting: its memory comes from the declared profile
and it expires or is reconciled through the shared execution-reservation
lifecycle.

Today the review-dependency image build is the only wired pending non-agent
reservation producer, so it is the only non-agent owner admission charges and
diagnoses. Admission's charging and diagnostics logic is itself generic over
any reservation whose kind is not `agent_run`, but `ExecutionReservation::KINDS`
only permits `agent_run` and `review_dependency_image`, and both the
`typed_owner` model validation and the database's
`execution_reservations_typed_owner` check constraint reject every other kind.
Acceptance and maintenance executions are the intended next producers, and
need two things before a pending request can reserve headroom: a kind/typed-
owner taxonomy change (extending `KINDS`, `typed_owner`, and a generated
migration for the check constraint) so the request can be represented as a
reservation at all, and the request-to-reservation lifecycle itself (create,
renew, reconcile, release under the required concurrency/expiry/cleanup
isolation) (#5520).

Agent admission and pending non-agent work read the same host-scoped snapshot
and reservation set under the scheduler admission lock. Existing observed agent
usage and a waiting reservation are charged once; an admission candidate may
exclude only its own still-waiting claim. Status changes do not release an
admitted or running owner until resource cleanup is verified. Expired,
cancelled, or crashed unstarted requests release only after the bounded
reconciler establishes that no creation intent or owned consumer remains live.
Diagnostics expose usable capacity, control-plane overhead, agent reservations,
and safe pending non-agent reservation summaries (owner scope, profile, age and
defer reason); they do not expose source payloads or provider handles.

### Backing-storage pressure

Docker-requested disk ceilings do not account for the daemon's image, build,
volume, WAL, or unrelated-workload consumption. Each execution backend may
therefore expose a bounded `backing_storage_observation` capability. A known
observation contains only its scope, available bytes, and observation time.
It never exposes daemon paths, mounts, credentials, or workload names.

The local Docker backend supports the capability only when an operator has
created an empty `.paid-capacity-probe` directory inside the selected daemon's
`DockerRootDir`, mounted only that directory read-only, and configured
`PAID_DOCKER_BACKING_STORE_PROBE_PATH` plus
`PAID_DOCKER_BACKING_STORE_DAEMON_ROOT`. Before measuring, the backend compares
the configured root with `Docker.info["DockerRootDir"]` from its selected Unix
socket daemon and verifies the probe mount metadata identifies that root's
`.paid-capacity-probe` child as the source for the configured probe path. The
backend decodes kernel mountinfo octal path escapes before comparing either
source or target, so daemon roots and probe paths containing spaces remain
verifiable. The supported devcontainer uses that verified root to mount only
`.paid-capacity-probe` at `/mnt/paid-docker-backing-store`; it never mounts the
daemon data-root tree. Missing daemon root evidence, a root mismatch, a remote
endpoint, an invalid source, or unverifiable mount provenance is an explicit
unavailable observation. It MUST
NOT treat the control-plane container's root filesystem as the Docker daemon's
backing store or guess a Docker root. Remote and unsupported backends report an
explicit unavailable/unsupported reason rather than inspecting local disk.
Kernel mount roots can name a different namespace path from `DockerRootDir`.
When those paths differ, bounded inspection through the selected daemon must
bind the current container's ID and hostname to the exact read-only bind
source and destination. A read-only kernel mount at that destination is still
required. An arbitrary matching basename, another container's inspection or
a writable mount cannot establish provenance.
The probe executes in a bounded process group that is terminated and reaped at
its deadline. Only a nonnegative integer byte count is known headroom;
missing, malformed, negative, or stale observations remain distinguishable
from known headroom and do not claim capacity.

Normal run admission applies a 5 GiB backing-storage reserve to every mode,
including provisioning and build consumers. A fresh known observation at or
below the reserve denies new execution with a one-minute bounded recheck and
an operator action to reclaim or expand the measured backing store. This does
not alter requested-resource ceilings, increase concurrency, or grant cleanup
authority. Existing runs, cancellation, and cleanup stay runnable. Operators
can inspect the safe scope, available bytes, timestamp, reason, and action in
the Docker-host capacity diagnostics.

## Accepted Divergence

RDR-005's host-side "one git worktree per agent run" model is superseded for
normal agent execution. Paid still keeps `Worktree` records and host-side
worktree flows for legacy metadata, conflict/maintenance paths, and explicit
bind-mount compatibility, but those legacy paths are not the current runtime
requirement for ordinary agent runs and should not be reintroduced as the
default design.

## Runner abstraction boundary (historical execution-runner workstream)

`ExecutionRunners` defines the domain-oriented runner contract that will
replace direct Docker API access in orchestration code. The interface is driven
by what `Containers::Provision` actually does today, not speculative
generalization, and is reviewed against the coupling inventory (#3337) to
confirm coverage.

Author-facing implementation guidance for a future second runner lives in
[`runner-authoring-guide.md`](./runner-authoring-guide.md). That guide is the
closeout document for issue `#3348`: it explains the contract objects, the
registration points (`resolve`, `for_type`, reconciliation), the shared
conformance coverage, the control-plane-to-runner ownership split, the
existing in-memory fake runner (`ContractRunner`), and the current
Docker-specific leaks a reviewer should still expect.

This boundary was originally planned under a provisional execution-runner
`RDR-054` label in issues `#3336`–`#3348`. That number now belongs to the
Prompt Assembly Service RDR, so the runner-boundary workstream is tracked here
in the container-runtime LLD plus the later execution-runner RDRs such as
RDR-057 and RDR-062. The 2026-08-27 closeout audit
([`audit-report-2026-08-27-execution-runners-closeout.md`](../../rdrs/audit-report-2026-08-27-execution-runners-closeout.md),
tracked by `#3661`) reconciled the full issue tree: ten of twelve child issues
are shipped, and `#3336` stays open pending only `#3345` (remove Docker
concepts from `AgentRun`/Temporal) and `#3348` (document a second runner
implementation) — no other residual gaps were found.

`#3345` stages the final higher-level cleanup by making the runner boundary the
authoritative orchestration contract without removing compatibility columns yet.
`AgentRun` exposes runner-oriented orchestration entry points
(`provision_execution_environment`, `execute_in_execution_environment`,
`cleanup_execution_environment`, `recover_in_flight_execution_environment!`,
`with_execution_environment`) and keeps the older container-named methods only
as explicit compatibility shims. Temporal phase tracking records
`provision_execution_environment` / `cleanup_execution_environment` as the
current orchestration phase keys while still labeling older persisted
`provision_container` / `cleanup_container` rows for historical compatibility.

- `ExecutionRunners::Base` is the abstract interface: `provision`, `start`,
  `running?`, `reconnect`, `status`, `cancel`, `cleanup`, `.compatible?`, `.ping`. Method
  names and parameters never reference Docker concepts.
- A runner owns the complete execution environment (primary workload, sidecars,
  services, network, workspace) as a single lifecycle, plus the watchdog logic
  (startup, idle, wall-clock, heartbeat, abort-pattern detection).
- Value objects consolidate existing patterns: `RunSpec` (what to run),
  `RunnerHandle` (opaque, JSON-serializable reference for recovery),
  `ExecutionResult` (outcome, including OOM and timeout classification),
  `ExecutionStatus` (lifecycle status: `:running | :exited | :oom_killed |
  :not_found`, returned by `Base#status`), `NetworkingPolicy` (adapts
  `NetworkPolicy::NetworkContract`, drops the Docker network name; carries
  `mode`, `firewall?`, `allow_destinations`, and the RDR-055 `egress_profile`
  — `:locked` (default), `:research`, or `:open` — so orchestration can
  request a per-run egress posture without referencing Docker- or
  network-specific concepts),
  `ServiceDeclaration`, and `ExecutionResources` (`cpu_cores`, `memory_mib`,
  `disk_gb`, `architecture`, `timeout_seconds`). Named presets (`small`,
  `standard`, `large`) are convenience expansions to explicit
  `ExecutionResources`; the runner still receives the fully resolved tuple.
- `ExecutionRunners::LocalDockerRunner` implements `Base` as a thin adapter over
  `Containers::Provision`: `#provision`/`#start`/`#running?`/`#reconnect`/`#status`/
  `#cancel`/`#cleanup` translate `RunSpec`/`RunnerHandle` to `Containers::Provision.new`,
  `#execute`, `#container_running?`, `#container_status`, `Containers::Provision.reconnect`,
  and `#cleanup` calls, and translate
  `Containers::Provision::Result` and its error classes into `ExecutionResult`
  and the `ExecutionRunners` error hierarchy. `RunnerHandle#metadata` carries
  the `agent_run_id`, `worktree_path`, and `environment` needed to reconnect a
  handle recovered after worker restart, since only the handle (not the
  original `RunSpec`) is passed back into later lifecycle calls.
  `Containers::Provision` itself is not modified. `ExecutionRunners.resolve`
  currently always returns `LocalDockerRunner`, since every existing backend
  (local Docker, remote Docker, Swarm) is a Docker transport.

### Host-specific default agent memory

Each account's Docker host owns an optional default agent memory request,
editable alongside its capacity settings. The initial configured defaults are
3 GiB for `hetzner-trial` and `digitalocean-trial`, and 4 GiB for `local`.
Host identifiers are account-scoped; resolving one account's default must not
read another account's configuration. Hosts without a configured default retain
the existing user memory setting and provisioner fallback.

Resource resolution applies explicit workload values and named presets before
the host default. An explicit larger workload request remains larger and must
pass ordinary capacity admission. Partial workload requests inherit only their
missing dimensions. CPU, disk, service-container limits, and learned workload
profiles retain their existing contracts.

Capacity admission resolves the candidate request separately for each eligible
host. Once a host wins admission, the queue records the complete resolved
resource tuple with the planned host and whether it came from an explicit
workload request before starting the workflow. Retries and reservation
accounting consume that recorded tuple. In auto memory mode, a tuple that only
records host/user defaults retains the learned workload-profile memory limit;
an explicit workload request remains fixed. Editing host defaults affects
future admissions; it does not resize running containers or change an admitted
run's requirements. Provisioning timestamps and spend accounting still begin
only after Temporal accepts the workflow start.

Explicit resource memory reaches both the provider-neutral `ExecutionResources`
and Docker's hard memory limit. The auto-mode learned-memory exception preserves
the existing OOM-growth loop for default-derived requests. Host concurrency
limits remain independent ceilings: increasing a remote ceiling to two does not
override memory admission, OS headroom, shared service consumption, or explicit
resource requirements.

Acceptance covers differing host defaults, tenant isolation, partial and explicit
requests, named presets, unchanged admitted requests after a settings edit, and
agreement between explicit admission, reservations, `RunSpec`, and container
limits.
Operating acceptance records each configured host default and verifies actual
container limits before claiming two-run capacity on either remote host.

### Persisted handle and recovery (historical execution-runner workstream)

A `runner_handle` jsonb column on `agent_runs` (alongside, not replacing,
`container_id`/`container_host`) stores the serialized `RunnerHandle` so a
Temporal activity retry can recover after a worker restart or failover. When a
retry finds a persisted `runner_handle`, `AgentRun#provision_execution_environment`
routes through `provision_via_runner`, which in turn routes through
`reuse_or_reconcile_via_runner`: it loads the handle via
`RunnerHandle.from_record`, checks `runner.running?`, and either reuses the
still-running environment or cleans up a dead/missing one before provisioning
fresh. A data migration backfills `runner_handle` from existing
`container_id` + `container_host` so legacy rows are immediately recoverable.
The column is also added to `container_pool_entries` and `service_containers`
so future pool and service-container code can store runner handles.

Smoke-preflight retry is also recovery-sensitive. A timeout can trigger
execution-preparation cleanup that clears the persisted environment reference
before the bounded smoke retry runs. The activity therefore confirms that the
persisted reference still identifies the same environment and that connected
environment is running before that retry. If either check fails, it preserves
the original preflight timeout and
diagnostics as the attempt outcome; it does not reconnect an invalidated
container or turn the failure into `ContainerNotProvisioned`. Reprovisioning
remains the fallback policy's responsibility and is performed only when a
later eligible runner can use the replacement environment. This leaves a run
that was never provisioned distinguishable from one removed after a failure.

### Supporting services, MCP sidecars, and the browser container (historical execution-runner workstream, #3343)

Postgres/Redis/Selenium service containers, `docker_image` MCP sidecars, and
the Playwright/Chromium verification container were the last Docker-specific
multi-container topology orchestration code still reached for directly. Phase
1 folds their provisioning/cleanup calls behind the runner boundary without
merging the Temporal activities that invoke them or changing per-run
isolation semantics (reference counting, per-run database naming).

- `ExecutionRunners::ServiceDeclaration` (`name`, `image`, `port`, `env`,
  `type` — `:database | :cache | :browser | :other`) is the provider-neutral
  shape for a supporting service. `RunSpec#services` is populated in
  `RunSpec.from_agent_run` by `Containers::ServiceProvisioner#service_declarations`.
  `ProvisionServicesActivity` persists the declaration array onto the run at
  provisioning time, keyed to the same `service_container_ids`, so later
  manifest generation reuses the point-in-time image/port/env values of the
  services the run is actually attached to. Older runs without the snapshot
  fall back to reconstructing from the referenced `ServiceContainer` rows
  without issuing Docker calls. This is what `RunSpec.from_agent_run` does
  after Temporal provisions services, MCP sidecars, and the browser container
  in Steps 1.5–1.7, before `ProvisionContainerActivity` builds the primary
  workload `RunSpec` in Step 2.
- `ExecutionRunners::Base` declares five additional lifecycle methods —
  `#provision_services`, `#cleanup_services`, `#provision_mcp_servers`,
  `#cleanup_mcp_servers`, `#provision_browser_container` — alongside the
  existing `#provision`/`#cleanup`. They are deliberately not folded into
  `#provision`/`#cleanup` in Phase 1: each still corresponds to one Temporal
  activity (`ProvisionServicesActivity`, `CleanupServicesActivity`,
  `ProvisionMcpServersActivity`, `CleanupMcpServersActivity`,
  `ProvisionBrowserContainerActivity`), preserving each activity's own retry,
  heartbeat, and error-handling behavior.
- `LocalDockerRunner` implements the five methods as thin delegates to the
  existing Docker-specific provisioners (`Containers::ServiceProvisioner`,
  `Containers::McpProvisioner`, `AgentRuns::Verification`) — the provisioners
  themselves, their reference counting, and their per-run database isolation
  are unchanged. Docker-specific error classes raised by those provisioners
  (e.g. `Containers::McpProvisioner::Error`, `AgentRuns::Verification::Error`)
  intentionally propagate untranslated through the runner boundary in Phase 1,
  so each activity's existing rescue logic keeps working unmodified.
- Stdio (`npx`-type) MCP servers remain agent runtime configuration, not a
  `ServiceDeclaration` — they are not Docker-specific and were already outside
  this abstraction's scope.
- Restricted-mode firewall rules continue to resolve service destinations
  through `Containers::Provision#firewall_service_destinations` (live Docker
  container IPs), a path independent of `RunSpec#services`; the new
  `ServiceDeclaration` array is additive information for the runner boundary
  and manifest, not a replacement input for firewall resolution.
- Phase 2 (out of scope here) would consolidate the five Temporal activities
  into `#provision`/`#cleanup` directly; that consolidation is intentionally
  deferred to avoid changing activity-level retry/heartbeat semantics in the
  same change as the abstraction.

### Workspace strategy isolation (#3342)

Workspace storage is expressed as a provider-neutral `WorkspaceStrategy` on
`RunSpec`, isolating workspace assumptions from Docker volumes and bind mounts
so a future remote runner (Fly, Cloud Run) can substitute object storage or
ephemeral disk without changing orchestration code.
The persisted `/workspace` working directory identifies the container's clone,
not a control-plane bind mount. Queue and provision capability checks derive
the same workspace strategy, while distinct host paths retain bind requirements.

**This PR (implemented).** Volume and bind translation; volume-name isolation;
orphan-cleanup delegation.

- `WorkspaceStrategy` carries `mode` (`:named_volume | :bind_mount | :ephemeral
  | :object_storage`), the workload `mount_point`, an opaque `reference`
  (volume name, host path, or storage URI — nil until provisioned), the
  `writable_dirs` the workload needs (`WritableDir`: path, size, mode, exec),
  and a `heartbeat` `HeartbeatConfig`. The default writable directories
  (`/tmp`, `/home/agent/.cache`) and the heartbeat `mount_point` are declared
  on the strategy as the provider-neutral shape; runner-specific credential
  tmpfs mounts (e.g. `~/.claude`, `~/.codex`) remain a Docker-implementation
  detail owned by `Containers::Provision`.
- `LocalDockerRunner` translates the `:named_volume` and `:bind_mount` modes
  to Docker operations: `:named_volume` constructs the per-run volume name
  (`paid-workspace-<id>`) inside the runner via `workspace_volume_name_for`
  and mounts it via `Containers::Provision`; `:bind_mount` forwards the
  host-path reference as `Containers::Provision#worktree_path`. Volume-name
  construction lives in the runner, so no orchestration code or the domain
  model builds Docker volume names.
- `RunnerHandle#workspace_ref` stores the opaque workspace reference for
  recovery and cleanup across the provision → start → cleanup lifecycle.
- `AgentRun#cleanup_orphaned_workspace_volume` delegates volume-name
  construction and deletion to `LocalDockerRunner#cleanup_workspace_reference`
  rather than constructing `paid-workspace-<id>` in the model.

**Deferred (see CONTAINER-RUNTIME-012, -013, -014).** Writable tmpfs layout,
heartbeat ownership, pool workspace through the runner.

- `WorkspaceStrategy#writable_dirs` is declared on the strategy with a
  `WritableDir#docker_tmpfs_options` helper that produces the same option
  string Docker consumes, but `Containers::Provision#host_config` still
  hardcodes its own `Tmpfs` block; the runner does not yet translate the
  strategy's writable dirs into Provision calls (CONTAINER-RUNTIME-012).
- `WorkspaceStrategy#heartbeat` (`HeartbeatConfig`) declares the heartbeat
  mount point on the strategy, but `Containers::Provision#prepare_heartbeat_dir!`
  still owns the host temp-dir vs. in-container tmpfs selection from the
  backend's host-path capability, and callers still pass `heartbeat_path:` to
  `LocalDockerRunner#start` (CONTAINER-RUNTIME-013).
- Pool workspace management (`paid-pool-workspace-<pool_entry_id>`) still
  lives in `Containers::PoolManager` and `Containers::Provision`; the runner
  does not yet own pool workspace construction or cleanup (CONTAINER-RUNTIME-014).

`Containers::Provision` is intentionally unchanged in this PR: the existing
default workspace strategy (named volumes with in-container clone), host
bind-mount support, and all provision-side workspace/heartbeat tests are
preserved until the deferred specs land.

### Egress profile propagation (RDR-055, this PR)

`ExecutionRunners::NetworkingPolicy` now carries an `egress_profile` field so
orchestration can request a per-run egress posture through the runner contract
without ever naming Docker networks, iptables rules, or gateway
implementation details.

- `egress_profile` defaults to `:locked` for every factory method
  (`proxy_restricted`, `subscription_auth`, `direct_outbound`), so existing
  callers preserve the production default.
- `:research` propagates through the same `RunSpec` → `Containers::Provision`
  → `ExecutionInputManifest` chain; downstream tooling (research broker,
  gateway) reads the profile from the manifest's networking section without
  the runner exposing the firewall translation.
- `:open` (operator-only break-glass) is carried through the same path; a
  future enforcement adapter can reject the profile for production restricted
  runs by inspecting `policy.open?` / `policy.egress_profile`.
- The factory methods and `NetworkingPolicy#with` (Data-defined) keep the
  profile immutable and provider-neutral: `LocalDockerRunner` only reads
  `egress_profile` through the policy object, never reconstructs Docker-side
  state from it.

### Remote execution manifests (RDR-057)

`ExecutionRunners` now also defines the provider-neutral manifests that cross
the control-plane/runner boundary for remote execution. The manifest contract
is explicit value-object data, not ad hoc hashes.

- `ExecutionInputManifest` is derived from `RunSpec` and carries repository/ref,
  execution spec, prompt/context references, service declarations, and the four
  transfer lanes from RDR-057: Git, control-plane API, object storage, and
  credentials.
- `ExecutionOutputManifest` is derived from `ExecutionResult` + `AgentRun` and
  carries result summaries, log references, verification results, durable
  binary artifact references, and git output identity (`branch_name`,
  `result_commit_sha`, PR/review identity).
- Durable binary artifact references are object-storage-first records with a
  content type, storage locator (`key` and/or presigned `url`), and run
  context (`account_id`, `project_id`, `agent_run_id`) so the control plane
  never needs runner-local files after cleanup.
- Binary artifact references distinguish trusted source lanes from
  agent-authored ones, and both are namespace-scoped. Artifacts persisted by
  the runner under `AgentRun#external_metadata["artifact_manifest"]` (e.g. by
  `Screenshots::ContainerCapture`) are runner-written, but the field is not
  exclusively runner-written — interop ingestion
  (`Api::Projects::ExternalAgentRunsController` → `AgentRuns::IngestExternal`)
  persists caller-supplied `external_metadata` verbatim — so their storage
  keys are honored only when they live under the project's own storage
  namespace (`Screenshots::Storage.namespace_prefix`). Artifacts persisted by
  `AgentRuns::VerificationResultRecorder` from the agent-written result file
  inside the container are untrusted input: their locators are URL-only. In
  both lanes a `key` under another tenant's prefix would otherwise be
  re-signed into a working presigned URL by any durable consumer, since the
  manifest contract says durable consumers re-sign from the key. The run's
  `account_id`, `project_id`, and `agent_run_id` are always authoritative; an
  artifact-supplied context value cannot override the run's identity, so a
  run cannot misattribute its artifacts to a different tenant in the durable
  manifest.
- Presigned URLs are ephemeral — they expire within the SigV4 one-week cap —
  so artifact manifests persisted as durable records on the run (e.g.
  `AgentRun#external_metadata["artifact_manifest"]`) carry storage keys only;
  durable consumers re-sign from the key
  (`Screenshots::Storage#previous_artifacts` is the established pattern).
- The manifest shape is deliberately host-path-free. Workspace translation and
  container/worktree identifiers remain runner-local implementation details;
  the manifest only carries repo/ref and declarative workspace mode.
- Secrets are excluded by construction. Credential lanes carry only references
  (variable names, service names, config keys) and never secret values; service
  declarations expose `env_keys`, not `env` payloads.

## Provisioning-intent ledger and ownership tags (RDR-060)

Every execution resource a runner creates is reconcileable to its Paid origin
even when the runner process dies between provider creation and handle
persistence. RDR-060 wires runner provisioning into an execution-resource
ledger and a stable ownership-tag set.

- `ProvisioningIntent` is the ledger row. A runner records one in the `pending`
  state BEFORE it issues the provider create call, capturing the runner type,
  resource kind, environment, account, project, run, attempt, and the ownership
  tags. When the create succeeds the runner captures the provider resource
  identifier (status `created`); when the handle is built it links the
  serialized `RunnerHandle` (status `linked`). A runner that cannot identify a
  resource kind provisions without recording a ledger row.
- `ExecutionRunners::OwnershipTags` is the stable Paid ownership-tag set
  (environment, account, project, run, attempt, resource kind). The Docker
  runner translates it to `paid.*` Docker labels via the provisioner's
  `ownership_labels:` option so the live resource carries the same attribution
  as the ledger row.
- `ExecutionRunners::ProvisioningLedger` owns the ledger lifecycle (record,
  link-created, link-handle, mark-failed) so each runner's `#provision` stays
  thin. Recording is required before the create call; the post-create
  transitions are best-effort so a ledger UPDATE can never mask a successful
  handle return.
- Runner capabilities (`#resource_kind`, `#supports_tagging?`,
  `#supports_listing?`) are declared on `ExecutionRunners::Base` with
  conservative defaults (no resource kind, no tagging, no listing) so a future
  remote runner that cannot tag or list degrades explicitly: it still records
  the ledger row with `tagging_supported: false` and emits a warning instead of
  failing provisioning.
- The crash window is reconcileable by design: a ledger row left in the
  `created` state with a provider resource identifier, plus the ownership tags
  burned into the live resource, lets a reconciliation scan locate the orphan
  without the persisted `runner_handle`.

`LocalDockerRunner` populates ledger data while preserving its existing
cleanup behavior (firewall failure still cleans up the live container). The
ledger is append-only for the provision lifecycle; cleanup does not delete the
ledger row, so a full provision → cleanup history remains for auditing.

## Runner capability validation (#3356)

Runner compatibility is now expressed as a small provider-neutral symbol set
carried on the runner contract, not as a growing list of ad hoc boolean checks
scattered across Docker-specific code.

- `ExecutionRunners::CapabilitySet` names the currently required execution
  features Paid actually uses today:
  `host_paths`, `service_containers`, `browser_sidecar`, `streaming_logs`,
  `direct_exec`, `persistent_workspace`, `architecture_x86_64`,
  `architecture_arm64`, and `arbitrary_disk` (`CONTAINER-RUNTIME-041`).
- `ExecutionRunners::CapabilityRequirements` derives the required subset for a
  run from deterministic local inputs only: workspace mode / worktree path,
  service declarations, verification-enabled browser usage, requested
  architecture, and requested disk (`CONTAINER-RUNTIME-042`). It does not talk
  to a provider API.
- `ExecutionRunners::Base.capabilities(backend:)` is the declaration point on
  the runner contract. Implementations return a capability set for the backend
  they are evaluating, then `ExecutionRunners::Base.capability_compatibility_for`
  computes missing capabilities and emits the clear mismatch message/log used by
  scheduling and fail-fast provisioning (`CONTAINER-RUNTIME-043`,
  `CONTAINER-RUNTIME-044`).
- `LocalDockerRunner` declares the full current Paid feature set for ordinary
  Docker execution. It narrows that declaration only where the backend transport
  already proves a real limitation today: a backend with
  `supports_host_paths? == false` drops `host_paths`, so remote Docker still
  fails bind-mount requirements explicitly while retaining the other Docker
  capabilities.
- Validation happens in both pre-provision entry points:
  `Containers::Provision.compatibility_for` derives requirements from the
  `AgentRun` for queue-time / host-selection checks, and
  `LocalDockerRunner.compatible?` derives them from the concrete `RunSpec` for
  direct runner compatibility checks. `LocalDockerRunner#provision` also runs
  the same mount-support and capability preflight before `build_gateway`, so a
  late direct provision path still fails before any Docker side effect.
- Capability mismatches are observable. The runner contract logs
  `execution_runners.capability_mismatch` with the backend, available
  capabilities, required capabilities, and missing subset; queue scheduling then
  surfaces the resulting compatibility failure through the existing
  `process_run_queue.host_unavailable` / `host_selected` logs.

### Immutable agent image registry (RDR-059)

`AgentImage` is the system of record for what image actually runs in
production. The model records the immutable production identity
`(account_id, registry, repository, digest, architecture)` — the OCI
content-addressed tuple — alongside the logical profile name used by
`Containers::ImageResolver` (e.g. `base`, `elixir-node`, `ruby`), a mutable
`provenance` jsonb for build metadata, a mutable `metadata` jsonb for
operations/runbook links, the upstream `built_at` timestamp, and a lifecycle
`status` of `active`, `deprecated`, or `blocked`.

- Identity fields are immutable after creation. A new build produces a new
  digest, which is a new row. This is the only safe way to keep history
  accurate: editing an existing row would silently rewrite what the registry
  claims was running on a prior run.
- `status` is the only mutating lifecycle surface. The state machine allows
  `active -> deprecated -> blocked` and `active -> blocked`; transitions are
  idempotent so retrying an Avo action or job does not double-stamp
  timestamps or replace the recorded reason. Records are never deleted, so
  audit and rollback queries see the full history.
- The `schedulable?` predicate is the single gate for new placements. Today
  it is `active?`, but exposing the predicate means future states (e.g.
  `quarantined`) do not have to be repeated at every call site.
- Local development and single-backend deployments continue to use the
  literal `paid-agent:latest` constant in `Containers::ImageResolver`; the
  registry is the production source of truth, not a replacement for the
  resolver. The two layers compose: the resolver decides which logical
  profile a run needs, the registry records which content-addressed image
  the production host pulled, and a future `ImageResolver#resolve!` will
  cross-check the resolver output against the active registry rows.
- Uniqueness is enforced on `(account_id, registry, repository, digest,
  architecture)`. The same digest on a different architecture is a separate
  image record (multi-arch images register one row per architecture). The
  same identity may be recorded independently by different accounts. Digests
  are accepted in bare-hex or `sha256:`-prefixed form and stored
  canonicalized as `sha256:<hex>`, so the two input forms cannot register as
  two rows and the digest-pinned reference is always a valid OCI reference.
- Change history is tracked with logidze (`log_data`), following the
  `docker_hosts` precedent: lifecycle timestamps capture what and when, and
  logidze captures who edited the mutable `provenance`/`metadata` fields.
- A partial index over non-active rows keeps audit and rollback queries
  fast as the active set grows; a `(account_id, name, architecture)`
  index supports the (profile, architecture) scheduling decision.

### Provider-neutral networking intent (RDR-062)

`ExecutionRunners::NetworkingPolicy` now names six coarse egress intents
instead of leaking Docker network names across the runner boundary:
`:no_outbound`, `:proxy_only`, `:git_plus_proxy`, `:approved_services`,
`:model_direct`, and `:explicit_internet`.

- The three legacy constructors (`:proxy_restricted`, `:subscription_auth`,
  `:direct_outbound`) remain valid for compatibility, but
  `NetworkingPolicy#canonical_mode` normalizes them to the canonical intent
  names so runner-side translation paths only need to understand one
  vocabulary.
- `ExecutionRunners::Base.supports_policy?` is part of the runner contract.
  `LocalDockerRunner.compatible?` rejects specs whose networking intent the
  runner cannot implement before any provision-side effects occur.
- `LocalDockerRunner` remains the only place that translates intent into
  Docker implementation details. The four restricted intents use the
  restricted `paid_agent` network plus an allowlist firewall whose scope
  depends on the intent; the two unrestricted intents use the infrastructure
  network without a firewall.

### No-shared-filesystem conformance coverage (#3401)

RDR-057's no-shared-filesystem execution model is enforced by a
provider-neutral conformance suite that any runner implementation includes.
The suite (`spec/support/shared_examples/no_shared_filesystem_conformance.rb`)
drives the complete normal create-PR lifecycle — clone, run, log capture,
artifact output, result manifest, and cleanup — through the
`ExecutionRunners` contract only, deriving its `RunSpec` via
`RunSpec.from_agent_run` so every runner conforms to the same canonical,
host-path-free scenario:

- Code transport is the input manifest's Git lane; the workspace stays
  declarative (mode + mount point) with no host reference.
- Durable outputs travel on the object-storage lane (binary artifacts) and
  the control-plane API lane (log refs, verification), with git output
  identity on the Git lane.
- The persisted `RunnerHandle` and both manifests carry no host filesystem
  paths (`NoSharedFilesystemConformance.host_path_strings` walks the
  JSON-native payloads for absolute-path strings, allowing only the
  declarative in-container workspace mount point).
- The contract surface — interface methods, parameters, and value-object
  members — carries no Docker `exec` / bind-mount / shared-directory
  vocabulary.

A runner that requires shared host storage fails the suite: it either cannot
provision the host-path-free scenario or leaks host paths into its persisted
handle or manifests. Negative controls
(`spec/services/execution_runners/no_shared_filesystem_conformance_spec.rb`)
prove the checks reject host-storage-requiring runners, handles, manifests,
and contract surfaces, so the suite keeps its teeth against regressions.
`LocalDockerRunner` passes as the baseline without weakening local Docker
development: its platform is stubbed with the constraint that
`Containers::Provision` receives `worktree_path: nil` (the in-container
clone path), while legacy bind-mount runs remain a compatibility path
outside the conformance scenario.

For a future second runner, the expected author/reviewer workflow is:

1. Implement a concrete `ExecutionRunners::Base` subclass under
   `app/services/execution_runners/`.
2. Register it in `ExecutionRunners.resolve(backend:)` and
   `ExecutionRunners.for_type(runner_type)`; add it to
   `ExecutionRunners.reconciliation_runners` only if it supports periodic
   resource listing/cleanup.
3. Prove it against the shared runner contract and the no-shared-filesystem
   conformance suite before relying on provider-specific integration tests.
4. Call out any unsupported current Paid feature explicitly, and reject it at
   `.compatible?` / `#provision` instead of silently degrading behavior.

The current leak inventory a second-runner review must evaluate is also
stable enough to name explicitly:

- `WorkspaceStrategy#writable_dirs` is still only intent; Docker tmpfs wiring
  remains in `Containers::Provision#host_config` (`CONTAINER-RUNTIME-012`).
- `WorkspaceStrategy#heartbeat` is still only intent; callers still pass
  `heartbeat_path:` to `#start` and Docker code owns setup/cleanup
  (`CONTAINER-RUNTIME-013`).
- Pool workspace allocation still constructs Docker volume identifiers in
  `Containers::PoolManager` (`CONTAINER-RUNTIME-014`).
- Supporting services, MCP sidecars, and the browser container already flow
  through runner lifecycle methods, but the Temporal activity topology still
  mirrors the Docker-centric provisioners and Phase 1 intentionally preserves
  their existing error classes.
- Database compatibility columns (`container_id`, `container_host`,
  `service_container_ids`, `docker_container_id`) still exist beside the
  provider-neutral `runner_handle`; new runners should extend the handle-based
  contract, not propagate those compatibility fields upward.

### Runner conformance benchmark methodology (#3358)

The shared runner contract tracked by `#3347` is also the home for provider
comparison readiness. This repository now defines that readiness surface
explicitly instead of leaving it implicit in smoke tests:

- `ExecutionRunners::ConformanceSuite.dimension_catalog` names the exact
  thirteen lifecycle dimensions that the shared suite must map to.
- `ExecutionRunners::ConformanceSuite.fixture_workload` defines the canonical,
  deterministic fixture repository used for comparison runs.
- `ExecutionRunners::ConformanceSuite::BenchmarkReport` defines the
  JSON-ready capture format for provisioning latency, cold-start latency,
  execution duration, cleanup latency, resource usage, cost, and per-dimension
  pass/fail evidence.

The no-shared-filesystem baseline now asserts this report shape as part of the
existing Docker conformance path, so the executable suite proves both contract
conformance and comparison-report compatibility. That stubbed baseline reports
only the dimensions it actually exercises and labels the workload it actually
ran; fixture metadata belongs only on runs that truly execute the deterministic
repository fixture. Future providers should add their evidence to the same
shared suite rather than creating a second benchmark framework.

### Execution resource ledger reconciliation (#3411)

Provision-time `runner_handle` persistence solves retry-time recovery for a
single workflow attempt, but it is not enough to keep cleanup durable across
provider drift, worker death, or reconciliation gaps. A separate
`execution_resources` ledger stores the provider-owned execution environments
Paid believes exist, plus cleanup state that survives job retries and workflow
restarts.

- Provisioning (runner and legacy Docker paths) upserts a single `environment`
  ledger row per `AgentRun`. The row records the provider identity
  (`runner_type`, `host`, `identifier`), the serialized `runner_handle` for
  handle-based fallback cleanup, and the opaque `workspace_ref`.
- Cleanup transitions the row from `active` to `cleanup_pending` before the
  provider call. If cleanup succeeds, the row becomes `cleaned`. If cleanup
  fails, the row remains `cleanup_pending` with durable failure metadata
  (`cleanup_attempts`, `next_cleanup_at`, `last_cleanup_error*`) so later
  reconciliation can retry with backoff even after the run record has cleared
  its direct container references.
- The legacy `ExecutionResources::Reconcile` service groups ledger rows by runner/provider and
  asks the runner for a tagged resource listing when supported. That lets Paid
  compare “what the ledger says exists” against “what the provider still
  reports”, mark provider-missing rows cleaned (only when the owning agent run
  is finished or there is no owning run; a still-running run whose listing is
  missing is left active with `reduced_confidence` so a transient listing gap
  cannot sever the live link between the agent and its container), retry
  `cleanup_pending` resources that are still present, and adopt
  tagged-but-untracked orphan resources for missing or finished runs into the
  ledger before cleaning them up.
- Providers without tag/list support do not block migration. Reconciliation
  falls back to `runner_handle`-based cleanup for `cleanup_pending` rows and
  marks those passes `reduced_confidence`, because the system cannot prove the
  provider inventory matches the ledger and cannot adopt unknown orphans from a
  direct listing.
- Existing Docker janitors remain in place. `DockerOrphanCleanupJob` and
  `AgentRunResourceJanitorJob` still provide immediate cleanup during the
  migration, while the ledger reconciliation loop becomes the durable source of
  truth for retries and orphan adoption.
- The scheduled job runs both ledger generations. Its legacy pass sends due
  Docker environment records with finished, nonretained owners through
  `AgentRunResourceJanitorJob`. Under the owner's lock it reloads the resource
  and rechecks state, provider, retry deadline, host and any current container
  identity. Targeted janitor retries lock and revalidate the ledger record and use its recorded
  container identity when the run's direct reference has already been cleared.
  Cleanup failures retain durable backoff, including non-Docker errors.
- Each pass attempts at most 25 legacy cleanups; skipped records do not consume
  that limit. Owners already locked by another operation are skipped without
  waiting. A modern discovery failure does not suppress legacy retries, and
  is still reported as a job failure. Job deadline exceptions stop either pass.
  Missing owners, ambiguous host provenance, other providers and standalone
  workspace records remain outside this Docker environment retry path. The
  newer provisioning-intent reconciler retains periodic discovery ownership.

### Agent-image install failure diagnostics

The agent image carries contract-owned CLI install recipes from
`agent-harness`. When a build fails in a post-install assertion, the
Dockerfile must say which assertion failed and print the small amount of local
state needed to diagnose it, because the contract/package may be correct while
the image environment is wrong (for example PATH, launcher location, execute
bit, or runtime version drift).

The Oh My Pi install block is the concrete guardrail here: after installing Bun
and the `omp` package, the Dockerfile validates the `omp` launcher and the Bun
version with explicit failure messages instead of chained silent `test` calls.
That keeps cross-architecture failures actionable without requiring an operator
to rerun the whole image build under an interactive shell.

Because the generic Bun installer can pick an `amd64` binary that assumes AVX2,
the agent image installs the contract-pinned Bun release asset directly,
verifies it against Bun's published `SHASUMS256.txt`, and falls back to the
baseline `bun-linux-x64-baseline.zip` asset when `/proc/cpuinfo` does not
advertise AVX2. That keeps the Oh My Pi install path compatible with older
`amd64` runners instead of failing inside the post-install assertions.

The agent-image workflow allows 90 minutes for a cold rebuild. Contract-owned
CLI upgrades invalidate the installation layers together, and the workflow
must retain enough time to rebuild them and run both smoke suites.

### Native dependency readiness for coding images

An ordinary coding image is not ready merely because the base operating-system
compiler packages are present. When the frozen application dependencies select
the source-pinned Temporal SDK, the image installs the exact Rust, Cargo and
protoc recipe from `bin/install-temporal-build-tools`, together with its
libclang and unzip inputs. The recipe owns the compatibility pin; the agent
image must not substitute a distribution Cargo or arbitrary latest release.

The image's smoke suite runs as the nonroot `agent` user against the checked-in
Gemfile and lockfile, uses a writable temporary Bundler/Cargo cache, and
requires the installed `temporalio` gem. This binds the result to the source
revision and dependency identity in the checkout. The image workflow then
records the tested immutable image digest in its normal metadata envelope.
Until an image has that receipt, it is not a readiness success. A mutable
development tag supplies no exact image provenance and must remain reported as
such; recovery is to build and publish/select a compatible digest, not to
rerun unchanged coding work or renew its allowance.

### Warden security-scanning CLI

The agent image ships [warden](https://github.com/getsentry/warden) (npm
package `@sentry/warden`) as the security-review CLI behind the
`security_scan` pre-commit check. Warden publishes no standalone release
binaries, so the image pins the npm tarball (`WARDEN_VERSION` + `WARDEN_CHECKSUM`
sha256) and installs it globally with `--ignore-scripts`, then smoke-checks
`warden --version` so a broken install fails the build loudly.

Warden is FSL-1.1-ALv2 licensed. Shipping the binary inside the image is a
permitted use, and the redistribution obligation is met by vendoring the exact
upstream `LICENSE` text into the image at `/opt/warden/LICENSE`. No warden
source or skill text is copied into Paid.

A default `warden.toml` policy is vendored at `/opt/warden/warden.toml`
alongside the license, and a `warden-scan` wrapper script (vendored like
`git-credential-paid`) makes the pre-commit command self-contained: it resolves
the scan range inside the container (explicit `WARDEN_BASE_SHA` if provided,
else the merge-base against `origin/HEAD`/`origin/main`/`origin/master`, else
`HEAD~1`), prefers a repo-committed `warden.toml` over the vendored default,
and runs `warden run <base>..HEAD --fail-on high`. Warden's analysis lanes are
model-backed; without a provider key in the container a run fails loudly
rather than reporting clean code, which is why the matching pre-commit
requirement defaults to warn mode.

## Prepared Ruby review dependency images

A prepared image supplies a project's locked Ruby dependencies to an explicitly
selected review run. The first pilot targets Paid's public repository and one
reviewed dependency identity. It starts disabled, does not replace the global
agent image, and does not select environments for coding, automatic reviews or
acceptance verification. Expanding that scope requires its own intent update.

Preparation/registration and review selection have separate default-off guards.
`prepared_review_dependency_builds` authorizes confirmed finite preparation for
the named project; it does not permit selecting the result for a review.
`prepared_review_dependencies` permits explicit review selection only after
successful build, cleanup, fresh native/boot checks and exact publication.
One authorized current-head pilot review completes the rollout evidence before
broader use. The operating project owns its real build record; private diagnostic
records from another project/database are not imported as operating successes.

Run the native bridge and worker lifecycle/boot checks from a fresh nonroot
checkout inside the admitted build container before committing its image. Keep
these commands in the dependency phase under its original execution permit,
deadline, output bounds and cleanup. A failed check prevents commit. This
supplies the native build evidence without an off-cycle acceptance container;
the selected review still verifies its actual checkout, image and dependencies.

### Identity and lifecycle

Reuse the tenant-scoped `AgentImage` registry and its active/deprecated/blocked
lifecycle. Do not create a parallel image catalog. Add a versioned dependency
manifest to its existing provenance. It binds the project ID and repository,
base image content identity, Ruby version/ABI, architecture,
Gemfile and lockfile hashes, every repository-local dependency input, the build
recipe hash and the retained terminal build receipt. Repository-local inputs
include every repository-local path gem. Unsupported external path dependencies
are an explicit preparation refusal rather than an incomplete identity.

The prepared bundle lives at `/opt/paid-review-dependencies/bundle`, outside the
review container's `/tmp` tmpfs and mounted workspace. Selected reviews receive
that Bundler path while retaining the normal writable per-run Bundler config;
ordinary runs retain `/tmp/bundle`. The image-backed bundle remains read-only
during reviews. The pilot passes read-only root, capability and no-new-privileges
settings in Docker HostConfig; top-level copies are not enforcement. The
bounding set retains CHOWN, DAC_OVERRIDE and FOWNER for Paid's trusted root
execs that initialize writable mount ownership and seed files, plus the existing
NET_RAW allowance. The nonroot agent has zero effective capabilities and
no-new-privileges; the image-backed bundle stays read-only.

The build record separately retains the exact source revision, so matching
dependency inputs can be reused for a source-only head change without losing
build provenance. An image's build receipt records the one attempt, assigned limits, actual
start/end time, terminal exit, immutable artifact identity and cleanup result.
A successful build and `bundle check` do not claim native tests passed. Mutable
provenance is copied into the run's audited selection snapshot; alteration or
revocation before provisioning invalidates selection instead of rewriting that
snapshot. New dependency inputs produce a new image identity and review choice.
Actor deletion nullifies the historical user reference without deleting build
receipts. Deliberate project deletion removes terminal receipts; active or
unreconciled owned work must finish or be reconciled first.
A source-only PR update may reuse a matching dependency identity, but its new
head still requires an ordinary current-head review.

### Independent bounded preparation

Preparation is a separately admitted operator action, not an automatic retry
inside a review. A confirmed project-authorized tool exposes preparation and
its receipt through the same service as the operator command. After enqueueing,
the service reloads the persisted status and receipt so completed inline or fast
worker execution is reported instead of the initial queued snapshot. Admission uses
existing capacity/spend policy and the selected backend's measured storage,
including the 5 GiB backing-store reserve. Unknown or stale capacity defers the
build. Preparation acquires an exclusive project/dependency claim before any
resource creation; concurrent requests cannot each spend a build attempt.

The owner-approved ceiling is one CPU, 3 GiB RAM, 128 PIDs and 2,700 seconds
wall time for the entire preparation, with no automatic retry. Admission must
reserve that memory in addition to existing work and preserve the physical
backing-store reserve throughout preparation. An insufficient ceiling ends as
unavailable; it does not silently expand. These are independent preparation
limits, not additions to a review's idle, retry or spend allowance. Each phase
has a 2 MiB output ceiling enforced during streaming, before Docker accumulates
the full output in Paid. Exhaustion terminates owned work; transport failures
retain partial output hashes, byte counts and sanitized diagnostics.

The revised ceiling authorizes one fresh pilot attempt after the 900-second
and 1,800-second attempts were exhausted. Its limits change the recipe identity;
prior receipts, deadlines and consumed attempts remain unchanged.
Memory reservation accounting reads each receipt's admitted ceiling, with the
configured ceiling as a fallback when historical limits are unavailable.

Public inputs and repository installation code run only inside the isolated
build container. The confirmed administrator action records the existing
`explicit_internet` networking intent for public package/source downloads and
uses its supported Docker network contract, without provider authentication. No provider credential, Docker socket or host source mount is
passed into it. Before repository code runs, the trusted setup installs a
namespace-local default-deny firewall: loopback/Docker DNS and public IPv4
HTTP/HTTPS are allowed; private/reserved destinations are denied and IPv6 is
disabled through the container sysctl. A failed enforcement command prevents
repository execution. NET_ADMIN is available only to trusted root setup execs;
repository installation runs as UID 1001 with zero effective capabilities and
no-new-privileges. The build never uses host networking or a privileged container.
The container fetches the exact public source revision and
verifies dependency hashes before executing repository installation code. Native package
preparation is separated from nonroot gem installation. A timed-out client must
terminate the owned build workload, retain its real terminal state, and verify
owned-container cleanup; killing the client alone is insufficient. Failed or
incomplete builds publish no selectable image. Retained images contain reusable
dependencies and provenance, never review credentials or another run's state.

The storage monitor is part of this terminal lifecycle: a monitor or its
forced-delete cleanup cannot prevent final receipt and status persistence. A
cleanup delete that races with another deletion is idempotent only after an
independent container lookup proves absence. The receipt retains sanitized
primary monitor and secondary cleanup failures separately; it preserves the
original execution receipt and consumed attempt without retrying or renewing
the build budget. A capacity deferral before a container creation request has
no allocation to prove absent and finishes with verified cleanup; once
creation is requested, a missing container handle is an unresolved cleanup
outcome until ownership-bound daemon evidence resolves it.

Scoped Docker calls, including image commit, use their remaining budget for both
the read timeout and monotonic request deadline. A shorter inherited read timeout
must not interrupt an otherwise valid operation; shared connection defaults remain
unchanged (CONTAINER-RUNTIME-064).

A Docker commit can finish after its client loses the response. An owner may
explicitly reconcile that immutable artifact using its digest. This requires all
native phases to have completed successfully, fresh proof that the owned container
is absent, matching build/owner labels, base image and architecture, and an image
created after the recorded response failure but within the original attempt budget.
Phase receipts must retain a SHA-256 output digest and an integer byte count within
the phase output budget. The committed layer chain must extend the admitted base,
and its entrypoint must remain unchanged.
Retain the original failed status, receipt and completion time in the recovery
record and audit the confirming actor. Reconciliation creates no container and
does not renew the consumed attempt. Only this verified completed artifact may
become successful; ordinary failed or incomplete attempts remain failed.
Publication, registration and per-review selection still require their normal
independent confirmations (CONTAINER-RUNTIME-076).

An image whose digest was already recorded before cleanup failed may also be
explicitly reconciled. Require the original successful phases and commit result,
the same recorded immutable digest, no monitoring failure, matching image
provenance, creation before the original terminal time and within its budget,
and fresh independent container absence. Preserve the failed receipt and actor
in the recovery record; no compilation or attempt renewal occurs
(CONTAINER-RUNTIME-079).

The first implementation supports only the measured local Docker backend at a
configured infrastructure rate of zero. Billed backends refuse preparation until
build usage participates in infrastructure spend accounting. Builds reserve
concurrency, CPU, memory and estimated disk through normal admission; only one
preparation may be active across the pilot. Preparation uses the `low_priority`
queue, leaving default workers available for admission and control tasks.
Build admission acquires the normal
queue admission lock nonblockingly while recording its reservation. Queued work
also reserves its provisioning-rate permit until execution or release, without
recording a false execution start. A queued build owns its reservation
until verified cleanup is recorded, including failed builds whose owned work
may still exist. Before resource creation, the worker
rechecks the verified backing store and authoritative local-VM available memory
against all queued/running reservations; it does not admit its own reservation
as a second candidate. Unknown physical memory remains a deferral. A capacity
deferral before resource creation releases the reservation and retains its
receipt without consuming the native attempt. Only a new confirmed preparation
request may requeue that deferred identity. Enqueue failures also release the
unspent reservation; reconciliation uses the latest confirmed queue time and
does not mistake cleanup from an earlier deferral for current completion.
Failed or exhausted executions are
never requeued. Build-only Git, Bundler and compiler environment variables are
passed to execution, not baked into the reusable image.
Unsupported backends refuse this explicit preparation/selection rather than
falling back to a different backend or mutable tag. A locally built image ID
remains diagnostic evidence, not an OCI registry manifest digest. Normal review
selection requires the published OCI identity and an active `AgentImage` row;
registry publication is a separate confirmed action after inspecting the built
artifact. Diagnostic container tests may use the exact local image ID before
publication. Multi-host rollout remains outside the pilot.

### Explicit run selection and verification

`trigger_agent_run` accepts an optional prepared-image record ID only for a
confirmed PR review. Authorization scopes both project and image to the tenant;
the manifest must additionally name that project/repository. The normal
confirmation, continuation-policy, source-PR identity and admission checks
remain mandatory. The tool lists eligible identities and their limitations;
`get_agent_run` exposes the selected snapshot and capability outcome. Selection
does not enable a project-wide default or dispatch another review implicitly.

Provisioning uses the selected exact image through the existing image option
and backend path. Pool acquisition must match that image, never the base image.
Reconnection retains the actual provisioned image identity. A revoked identity,
wrong host/architecture or absent image ends with an actionable unavailable
outcome before provider execution, with no build-on-demand retry.

After cloning the actual PR head and before repository validation commands,
Paid compares all dependency input hashes and the actual runtime ABI/platform
with the snapshot. It verifies the image's real content identity and runs a
bounded `bundle check` inside that fresh nonroot container. Any mismatch or
failed check prevents use as a prepared environment; it does not silently
substitute another bundle, install again or claim local test coverage. The
existing review policy governs whether an honest limited review is possible.
The review's single visible 120-second preparation allowance is unchanged.
Each review writes only into its own container/workspace, never a shared
writable dependency cache.

### Decisions and alternatives

| Decision | Alternative | Rationale |
| --- | --- | --- |
| Reuse `AgentImage` and existing provisioning | Separate dependency image registry and scheduler | Preserve tenant/lifecycle auditing and avoid competing placement paths |
| Explicit per-review selection | Project-wide automatic selection | Bound the pilot and make identity choice inspectable before execution |
| Immutable dependency image with isolated writes | Shared writable bundle cache | Prevent one review from altering another review's dependency state |
| Separately admitted finite build | Longer/repeated review installation | Keep review limits and account for preparation as real work |
| Verify inputs after actual checkout | Trust the PR's earlier cached head | Detect head races and repository-local dependency changes |

### Design probe and verification plan

The decisive pilot is the exact dependency identity used by PR #5899, followed
by a fresh nonroot checkout, `bundle check`, native worker lifecycle/boot tests
and one separately authorized current-head review. Record the actual revision,
image, platform, commands, limits, terminal results and cleanup in the
available devcontainer; no production environment is implied.

Before enabling selection, test a source-only head change, changed Gemfile or
vendored input, other-project/account image, revocation between confirmation
and provisioning, pool image mismatch, reconnect, missing image/tools, wrong
ABI/platform, silent setup, terminal failure, timeout, cleanup failure and
concurrent/exhausted preparation. A cleanup failure leaves the attempt failed
and prevents selection even if an image was partially produced. Historical
reviews and canonical acceptance attempt histories remain intact.

## Dev/test Compose identity isolation (#5941)

The devcontainer (`.devcontainer/compose.yaml`) is Paid's only operating
environment: an explicit Compose project name `paid` and, because its
`rails-app` service declares no `image:`, an implicit build-image tag
`paid-rails-app:latest`. The root `docker-compose.yml` is a separate dev/test
stack that builds the same `.devcontainer/Dockerfile` for its own `web` and
`worker` services, documented in `CONTRIBUTING.md`/`README.md` as an
alternative to the devcontainer. It declares no Compose project name of its
own, so Docker Compose falls back to the checkout directory's basename —
which the documented clone command (`git clone ... && cd paid`) makes `paid`
by default. Nothing before this fix stopped a dev/test invocation of that
stack from resolving to the operating project name, letting a build, tag,
recreate, or cleanup action land on the devcontainer's project, containers,
or volumes instead of its own.

`.devcontainer/ensure-networks-and-qdrant.sh` already runs
`docker compose -f docker-compose.yml up -d qdrant` without a project-name
override, and intentionally shares the `paid` project so its Compose labels
match the devcontainer's. That script reads network labels off the already-
created `paid_internal` network rather than asserting a literal project name,
so it stays correct regardless of what project name a separate invocation of
`docker-compose.yml` resolves to. It is the normal devcontainer startup path
and is unchanged by this fix.

**This PR (implemented).** `bin/dev-compose` wraps
`docker compose -f docker-compose.yml` for the dev/test stack. It resolves
the Compose project name from, in order, the last explicit
`-p`, attached `-pNAME`, or `--project-name` option in Docker Compose's
global-option prefix (matching Docker Compose),
the effective `COMPOSE_PROJECT_NAME` (the process environment, then selected
`--env-file` values or the project `.env`), or a deterministic checkout-scoped default formed from
the checkout root's SHA-256 digest. Before
building the `docker compose` invocation, it rejects a resolved name matching
the operating devcontainer's project (`paid`) or implicit build image
(`paid-rails-app`), exiting non-zero without ever invoking `docker`. An
accepted explicit name is forwarded as-is (no duplicate `--project-name`
flag); an accepted default or environment-sourced name is passed through
`--project-name` so the dev/test stack's containers, build-image tags, and
named volumes (e.g. `postgres-data`) are scoped under a project distinct from
the devcontainer's and other worktrees, while repeated calls from one checkout
retain the same stack. `docker-compose.yml` itself is left unchanged so
`ensure-networks-and-qdrant.sh`'s shared-labels behavior keeps working.

### Decisions and alternatives

| Decision | Alternative | Rationale |
| --- | --- | --- |
| Guard script resolves and rejects before invoking `docker` | Add a `name:` key to `docker-compose.yml` | A static YAML default can still be overridden by an ambient `COMPOSE_PROJECT_NAME`/`.env`/`-p`; it also changes the project name `ensure-networks-and-qdrant.sh` relies on for the shared `paid` project |
| One small wrapper script (`bin/dev-compose`) | A new build-orchestration framework/Makefile | The collision is a single resolved identity; a guard at the existing `docker compose` call site is sufficient |
| Reject matching reserved names, not auto-rename | Silently substitute a safe name when a reserved one is requested | An explicit rejection surfaces the mistake instead of masking it with a different stack than the caller asked for |

### Devcontainer remote Docker credentials

The development runtime reads client TLS files from the paths in
`CONTAINER_BACKENDS_CONFIG` on each Docker connection. A dedicated Compose
volume preserves `~/.local/share/paid/runner-tls` across devcontainer
replacement. Only the Rails devcontainer mounts it. The encrypted Docker host
inventory supports setup and recovery, while the runtime uses the explicitly
configured files. Operators install or rotate credentials in the volume.

## Automatic prepared review admission

The default-off `automatic_prepared_review_dependencies` project flag authorizes
normal automatic PR reviews to select registered prepared images. It is separate
from explicit pilot selection and build authorization. The initial scope remains
the public viamin/paid repository in the development local Docker environment.
Enabling it does not build,
publish or register an image or change either pilot flag. Existing explicit
selections, manual reviews and already-provisioned environments retain their paths.

Before provisioning, read the current PR head through uncached refs and collect its
bounded dependency hashes without executing repository code. Cache only immutable,
project-scoped input hashes. Match the complete manifest key against a successful,
cleaned-up registered build on the admitted local host, including the base image,
recipe, project/account, Ruby version/ABI, platform and architecture. Snapshot the
exact selected identity once; existing revocation, host, image-content and fresh
nonroot checkout checks remain mandatory. A head race that changes dependencies
fails the existing checkout verifier. Selection I/O has a finite 60-second bound.

Prepared images are an optional optimization. A missing, incompatible,
unregistered or unavailable image, or a bounded selection lookup failure, records
`fallback` with a sanitized reason. The run then uses the ordinary isolated
review container and its bounded dependency setup. Disabling
`automatic_prepared_review_dependencies` skips image lookups; it does not disable
reviews and is never reversed by recovery. Explicit selections and prepared-image
verification remain strict trust boundaries.
Unused automatic selections are discarded when the fast path is disabled, before
any container is created. Explicit selections and live containers remain intact.

Historical pre-execution environment failures no longer block normal review
admission. A historical limited review can receive one ordinary fallback attempt
per current PR head, within existing review budgets. The run records fallback
selection before provider execution; its receipt and checked-out revision prevent
repeated scans from requesting the same limited fallback again. Head identity
uses `expected_remote_head_sha`, then `pre_run_head_sha`, then the admission
receipt head before checkout. `base_commit_sha` is a merge-base and cannot
establish this identity; actual checkout supersedes an earlier admission head. Existing queue
locking and active-run checks deduplicate wakeups. Unposted provider failures
retain bounded retries. A changed head or newly compatible unattempted image can
permit a later review; neither image selection nor static review supplies missing
validation or clean-review credit. Static findings retain their repair path.

### Independent preparation

Prewarming and explicit preparation retain the existing scheduler-owned admission
path and deduplicate requests for a project, host and dependency fingerprint.
Image building, capacity deferral and separate authorized registration never gate
reviewer execution. Successful unregistered builds remain visible pending work.
Consumed, cancelled or expired builds never silently gain another attempt.

Preparation and read-only selection share manifest construction and compatible
image lookup. Provisioning and checkout still revalidate selected identities to
catch source drift, revocation and local image changes. A periodic prewarm uses a
verified current default-branch revision; unknown identity fails visibly rather
than falling back to an old build revision. Prewarming does not delay development
updates or claim operating readiness.

Historical automatic reviews with a versioned `compatible_image_unavailable`
unavailable receipt do not count as executed reviews in in-memory or database
budgets. Actual fallback reviews and their execution failures retain normal
accounting, even when no prepared image was available. History remains intact.

## Prepared native closeout environments

The default-off `prepared_closeout_dependencies` project flag authorizes
admitted native merged-revision closeout verification runs to reuse a
registered prepared image. It is a third, separate guard: enabling it neither
builds nor registers images nor changes review selection, and none of the
review flags enable closeout selection.

Selection reuses the registry, snapshot and verification trust boundary with a
`closeout` selection mode. A claimed run resolves its own merged target
revision through the project's repository boundary, builds the dependency
manifest for exactly that revision, and matches it against a succeeded,
cleaned-up registered build on the admitted host; a different build source
revision is acceptable because inputs are content-addressed. The snapshot is
pinned per run in `external_metadata` — never as a project image default or a
worker source change — while the run's mapping, criterion, recipe and
merged-SHA columns stay authoritative.

Because an enabled flag is an explicit environment requirement, a project with
no compatible registered image records an actionable unavailable outcome
instead of silently rebuilding dependencies in the ordinary container.
Provisioning, drift, revocation, host, architecture and checkout verification
share the review path's checks, and the resulting evidence — image, target,
recipe identities, command result and cleanup — stays in the normal
technical/closeout envelope. Live-target measurements and acceptance
authority are untouched; the owning design is
[`docs/intent/native-closeout-validation/`](../native-closeout-validation/).

## References

- `app/services/containers/provision.rb`
- `app/services/execution_runners.rb`
- `app/services/execution_runners/base.rb`
- `app/services/execution_runners/local_docker_runner.rb`
- `app/models/execution_resource.rb`
- `app/services/execution_resources/reconcile.rb`
- `app/jobs/execution_resource_reconciliation_job.rb`
- `app/services/execution_runners/provisioning_ledger.rb`
- `app/models/provisioning_intent.rb`
- `app/services/containers/resolve_host_for_run.rb`
- `app/services/containers/backend_scheduler.rb`
- `app/services/containers/service_provisioner.rb`
- `app/services/capacity/docker_snapshot.rb`
- `app/services/capacity/run_admission.rb`
- `app/models/agent_run.rb`
- `app/models/agent_image.rb`
- `db/migrate/20260817195654_create_agent_images.rb`
- `spec/services/containers/provision_spec.rb`
- `spec/models/agent_image_spec.rb`
- `spec/services/execution_runners_spec.rb`
- `spec/services/execution_runners/base_spec.rb`
- `spec/services/execution_runners/local_docker_runner_spec.rb`
- `docs/intent/container-runtime/runner-authoring-guide.md`
- `spec/models/provisioning_intent_spec.rb`
- `spec/services/execution_runners/no_shared_filesystem_conformance_spec.rb`
- `spec/support/no_shared_filesystem_conformance.rb`
- `spec/support/shared_examples/execution_runner_contract.rb`
- `spec/support/shared_examples/no_shared_filesystem_conformance.rb`
- `app/services/execution_runners/conformance_suite.rb`
- `docs/intent/container-runtime/runner-conformance-benchmark-methodology.md`
- `spec/services/containers/service_provisioner_spec.rb`
- `spec/services/capacity/docker_snapshot_spec.rb`
- `spec/services/capacity/run_admission_spec.rb`
- `spec/services/containers/backend_scheduler_spec.rb`
- `spec/requests/agent_runs_spec.rb`
- `spec/jobs/process_run_queue_job_spec.rb`
- `bin/dev-compose`
- `spec/lib/dev_compose_spec.rb`

Stopped host-scoped service runtimes retain their `runtime_host` for administrative
cleanup and reconciliation even when their active container ownership is cleared.

The [remote runner provider trial guide](../../guides/remote-runner-provider-trial.md)
owns the operator walkthrough. The [trial acceptance record](../../experiments/remote-runner-trial-acceptance-2026-11-29.md)
tracks exercised behavior and remaining live checks.

Failure inspection captures container identity, observation time, lifecycle
timestamps and memory limits before cleanup. Watchdog stop requests/outcomes
identify the affected container. Missing inspection is unknown evidence;
exit 137 alone does not prove OOM or identify who stopped the container.

### Command input diagnostics

The provisioned-container execution boundary records argv and exec-environment
override counts, byte sizes including terminators, and largest entry sizes.
Override sizes do not measure the inherited container environment. The standalone
text executor additionally records argv bytes and the final child-environment byte
size after credential materialization and bootstrap-variable removal. These facts
accompany failed results and runner attempts without retaining argument or
environment values, and do not prove a platform's aggregate kernel limit.
Provider-owned prompt transport remains in agent-harness; Paid preserves content
and does not truncate prompts to fit argv.

Watchdog threads queue stop and polling events in memory. The execution thread
persists them after watchdog teardown, preserving tenant context and keeping
database logging outside the stop path. A stop completion interrupted by teardown
remains unobserved.

## Central execution admission

The [execution-admission design](../execution-admission/execution-admission-design.md)
and Final [RDR-084](../../rdrs/RDR-084-central-execution-admission.md) govern extending
shared scheduling to every Paid-owned execution producer, with protected
interactive capacity and fenced provisioning. These unchecked delivery claims
are not a replacement for the current admission or cleanup contracts and do
not authorize off-cycle resources or a runtime rollout.

## Fallback commit lockfile validation

Before committing leftover agent changes, Git operations validate staged Bundler
lockfile checksum metadata with the installed Bundler parser in the existing
agent container. Git path lists cross normal execution sanitation as encoded
NUL-delimited data, then decode before validation. Logs retain their existing
NUL sanitation; path boundaries must not depend on raw NUL output surviving it.
Treat option-like lockfile paths as literal validator arguments.
Use native APIs shared by installed Bundler 2 and 4, and resolve
PATH sources against the lockfile's own Gemfile or gems.rb directory. A malformed
lock is invalid metadata; missing parser/tooling or manifest context is unavailable
validation, not evidence that the lock is invalid. Validation covers every recorded platform, including entries
unused on the current host. Empty RubyGems checksums and malformed metadata
refuse the fallback commit; unavailable validation preserves staged work and
reports a bounded failure naming the affected staged paths and a Bundler repair
and retry route, without exposing lockfile contents or raw transport output.
Paid-owned verification must preserve the dependency lockfile state it received.
Only resolved runnable before-commit checks need that inspection. Empty,
performance-only and after-commit-only configurations retain the evaluator's
no-container path; inspection does not add a reconnect or failure before a check.
A check that changes a lockfile blocks publication and retains that work for
repair, even if the resulting metadata parses. Agent dependency edits already
present before verification remain eligible for the staged validation.
Lockfile failures use the existing `PostRunBookkeepingFailed` outcome and bounded
container retention; they do not turn the responsible run into a success.
Inspection preserves bounded reconnect retries and forwards cancellation rather
than treating it as unavailable verification. An inspection reconnect failure
retains the existing operational-failure classification for PR escalation.
Legacy lockfiles without checksums and non-RubyGems sources
retain Bundler's rules. Validation does not resolve dependencies, change pins,
restore a prior lockfile, grant another attempt, or substitute for CI and review.

## Fallback commit merge imports

The fallback commit's existing per-focus file limit counts agent changes rather
than unchanged content imported from a verified base branch. For an actual merge
with one incoming parent, Git operations may exclude staged nondeleted paths
whose indexed content and mode match that parent. The parent must be the current
named base of the run's source PR, or the current default branch for a run
without a source PR, verified through the project's GitHub client. An older
parent requires provider evidence that it is an ancestor of that verified tip;
a container's local remote-tracking ref is insufficient.

Missing, malformed, ambiguous or unavailable merge evidence retains the ordinary
file count. Agent edits and conflict resolutions that differ from the verified
parent still count. Every staged path remains subject to the artifact and
lockfile guards, including paths excluded only from counting. Rejection retains
the merge and staged work; it does not increase limits, renew attempts or grant
publication authority.
After provider verification, refresh the staged path list before counting and
validation so changes staged during that I/O receive the same guards.
Recheck the incoming parent after provider I/O; a changed or unavailable parent
retains the ordinary count.

### Blob size validation before auto-commit (#6298)

Before the safety-net commit, inspect changed, nondeleted index object metadata
and reject blobs larger than GitHub's 100 MiB limit (104857600 bytes). The
publication guard also checks newly reachable history, including intermediate
blobs absent from the final tree; its contract belongs to
[PR branch publication](../pr-branch-publish-integrity/pr-branch-publish-integrity-design.md).
Use NUL-delimited raw index metadata and object IDs, never path interpolation,
contents, text conversion, filters or hooks. Bound each scan to 100000 objects,
30 seconds and three diagnostic object IDs/sizes; unavailable or incomplete
metadata fails closed. Preserve source hunks, index, history and existing
count/path/lockfile controls. A staged large-file-storage pointer is measured as
the Git blob it actually stores; no asset conversion or storage-policy change
is authorized. Rejection grants no additional attempt or success.

## Pre-start failure evidence

Before main execution, runner fallback retains available terminal container
state before cleanup under `RUNNER-FALLBACK-025`. Missing inspect/event receipts
leave termination provenance unavailable. Exit status alone does not identify
OOM or signal ownership. The review stop and release boundary are owned by
`REVIEW-RESULT-005`; optional setup fixes do not establish a historical cause.
