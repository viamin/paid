---
parent: PAID
prefix: TEMPORAL-ORCHESTRATION
---

# Low-Level Design: Temporal Orchestration

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment backfills the implemented orchestration foundation described in
> `docs/rdrs/RDR-002-workflow-orchestration.md`.

## Purpose

Paid uses Temporal for durable, replay-safe orchestration of long-running agent
and automation workflows that must survive process restarts, cancellations, and
retries.

## Shipped Architecture

The shipped implementation uses the official `temporalio` Ruby SDK. Client
connections are created lazily from Rails so boot time does not eagerly load the
native Temporal client stack.

Native custom-slot permit cleanup must unregister Ruby GC roots on a Ruby
thread. The worker SDK must include the upstream deferred-cleanup fix
([sdk-ruby#569](https://github.com/temporalio/sdk-ruby/pull/569)); releasing
roots from Tokio threads can corrupt the GC root list and freeze or crash the
worker. Paid uses Temporal SDK 1.12 with its supported JSON 2.x dependency.
Core activity-map locking can also wait synchronously for a Ruby custom-slot
notification. The heartbeat bridge must release the Ruby GVL before entering
Core; otherwise a heartbeat can retain the GVL while waiting for the map mutex
and prevent the slot notification from releasing that mutex. Until an upstream
release contains that correction, the dependency uses an immutable source ref.
Source builds provision checksum-verified Rust and protoc plus libclang before
Bundler in setup, CI, and the image build stage. Build-only tooling stays out of
the final runtime image. SDK adoption preserves task queues, admission limits,
and workflow commands and is verified against saved workflow histories and
native permit lifecycle acceptance runs. Both poller types explicitly use the
fixed `SimpleMaximum` behavior so the SDK's autoscaling defaults cannot change
admission's poll budgets. Worker boot activates Bundler before readiness helpers
load dependencies such as JSON.

Native lifecycle acceptance runs in its dedicated subprocess. Its fixture stays
outside Rails' automatically loaded spec support, so loading ordinary service
tests does not initialize native acceptance classes. The lifecycle test still
requires the real pinned bridge and retains its completion assertions.

Workflow and activity code lives under `app/temporal/workflows` and
`app/temporal/activities`. This is the intentional shipped path layout,
replacing the earlier illustrative `app/workflows` and `app/activities`
examples in the RDR.

Temporal payloads use a Paid-owned `json/plain` converter. It calls JSON with
keyword options and does not enable object additions, matching the JSON 3 API
and preserving safe, deterministic serialization for clients, workers, and
checked-in workflow replay histories.

Evolution histories retain their original initial activity commands. Workers
connect through `Paid.temporal_worker_client`, and replay verification explicitly
uses the same Paid converter. Representative prompt-evolution and
coordination-policy-evolution histories must replay successfully; a changed
initial activity type must be rejected as nondeterminism. The supported SDK/JSON
combination may also replay these histories with its default converter, so default
success or failure alone does not prove the configured Paid boundary or establish
the cause of an opaque historical failure. Recovery operators inspect the exact
execution's decoded history and loaded worker identity separately. `RUNNING`
status and an empty activity list are observations, not liveness or authority to
discard work. Source delivery does not authorize cancellation, termination,
reset, replacement work, retry changes, budget changes or completion.

Cold-process tests use temporary, valid encrypted credentials and the isolated
test database in read-only mode. They keep job execution and cron disabled while
booting the real development application, so boot temperature can be tested
without production credentials or background work.

A second replay boundary is worker boot temperature. A worker that has not
eager-loaded the application resolves autoload-managed constants lazily, and
workflow code that references them from inside `execute` runs Zeitwerk's
Monitor-locked directory autoload on the workflow thread. Temporal's
illegal-call tracer rejects that `Monitor#synchronize` call as
nondeterminism, so the workflow task fails and the execution keeps retrying
without doing business work. The evolution workflows therefore resolve their
service constants (for example
`CoordinationPolicyEvolution::PrepareInputs::POLICY_TYPE`,
`PromptEvolution::SampleRuns::QUALITY_THRESHOLD`, and
`StyleGuideEvolution::SampleRuns::DEFAULT_SAMPLE_SIZE`) when the workflow
file loads during worker boot. The in-process replay fixtures run after
`Rails.application.eager_load!` and cannot surface this failure, so a separate
cold-worker verification boots a fresh development worker without eager
loading, follows `bin/temporal_worker`'s route/activity/workflow boot order,
confirms the coordination-policy and prompt-evolution namespaces are still
pending autoloads after activities and before workflows load, and replays the
  coordination-policy, knowledge, prompt, strategy, and style-guide evolution
  histories with the Paid converter (`script/temporal/replay_cold_worker.rb`).
  Recovery coverage claims for evolution workflows require that cold check, not
  only the eager-loaded replay.

Paid runs separate Temporal task queues for polling and agent workloads. Poll
work is isolated from long-running agent execution so time-sensitive repository
polling does not compete with broader execution throughput.

The poll queue also carries the bounded `CheckProxyHealth` control activity.
Both worker modes already register that activity. Health checks retain their
30-second execution bound, 600-second recovery window and existing retry
backoff; they do not occupy a long-running agent activity slot while waiting
for the proxy. No activity-slot count or worker process is added. Other agent
activities retain their existing routing. The
`proxy-health-control-routing-v1` Temporal patch keeps recorded legacy health
commands on their original queue and failure behavior; new histories use the
control route (#5240).

A health activity that never obtained worker execution is a scheduling failure,
not evidence of a proxy outage. New histories distinguish schedule-to-start,
execution timeout, an exhausted recovery with an observed `ProxyUnhealthy`
cause, and exhausted recovery without that observation. A zero final attempt's
start-event ID does not prove that earlier retry attempts never executed;
schedule-to-close exhaustion without a supported endpoint observation remains
unknown recovery exhaustion. Messages contain only
bounded fixed categories and deadlines. Configuration errors and cancellations
retain their existing paths. These control failures leave a successful agent's
work eligible for the existing container-retention/recovery path and its finite
TTL; a failure before successful agent execution does not retain an otherwise
unused execution environment. A failed health check does not authorize push,
mark the run successful, replay coding work, or bypass the health gate.

Failure publication also needs short control capacity (#5248). New histories
route only `MarkAgentRunFailed` through the existing poll pool, retaining its
30-second execution bound and three-attempt retry policy, with a 120-second
total scheduling/recovery bound. The `failure-bookkeeping-control-v1` patch
preserves legacy routing and options. Long-running analysis and coding, normal
cleanup ownership and resource limits do not move into the control pool.

The activity retains its existing locked terminal-state guard: a late failure
cannot replace an already completed or cancelled run. Workflow cancellation
does not publish a fabricated failure. If bounded failure publication itself
fails, new histories preserve the original workflow failure, log the unavailable
bookkeeping operation and continue normal cleanup/janitor handling; they do not
invent a terminal database write, assessment or renewed retry allowance.

The stale-run detector may reconcile missing failure bookkeeping before the
execution-age timeout only after fresh Temporal evidence reports FAILED for
the same stored workflow identity, including its execution run ID when recorded.
The latest owned container, service and worktree cleanup phases must have
completed, with no container, runner or service-container identity remaining.
Retained worktree records must be marked cleaned; an archived path must match
its cleaned record. Preserve these records and service configuration history
without repeating cleanup. Active or unverified worktree ownership defers recovery.
Inspect at most five candidates per sweep with five-second, nonretrying status
reads. Recheck identity, cleanup and running state under the row lock; preserve
finished runs, withheld verification, human issue decisions and original scope
evidence. Record failure, not an invented timeout, and resume normal queue
processing without replaying work or renewing an allowance. Unknown or live
workflows retain their existing recovery policy (TEMPORAL-ORCHESTRATION-032).

Report-only acceptance audits do not provision a coding container, MCP server,
service container, or worktree. New histories resolve cleanup ownership from
the persisted run and execution-resource ledger behind the
`cleanup-owned-resources-v1` Temporal patch before scheduling cleanup, through
the same detached-cancellation boundary the cleanup commands below it use
(`run_cleanup_activity`) and routed to bounded poll/control capacity. Both
properties matter: the detached boundary keeps the resolver schedulable when
the workflow token is already cancelled, so cancellation cannot skip
owned-resource cleanup; the poll/control routing keeps this cheap metadata
read off the agent queue, so a saturated agent pool cannot stall it either.
Empty ownership skips all cleanup and janitor commands; a persisted
container/runner handle or active ledger entry, MCP/tool-sidecar ID,
service-container ID, or active worktree retains the corresponding existing
cleanup and finite janitor path. The resolver's bounded failure fails safe to
the legacy cleanup set. Unpatched histories retain their recorded cleanup
commands. Only this metadata read moves to control capacity; expensive
cleanup commands and long-running AI work remain on the agent queue (#5266).

Workflow-task interruptions are not application outcomes. For new histories,
select `cleanup-after-workflow-outcome-v1` before scheduling the first activity.
An interruption outside Ruby's `StandardError` application-error hierarchy must
escape without cleanup or terminal-state commands. Otherwise cleanup can yield,
commit a partial task, and leave a history whose cleanup marker is absent on
ordinary replay. Success, application failures, and cancellation retain their
existing cleanup paths. Unpatched histories retain legacy ordering; the guard
does not repair an already contaminated history (#6148).

Post-push source-closure parking is also short control-plane state publication
(#5268). New `AgentExecutionWorkflow` and `SourceClosureRecoveryWorkflow`
histories route only `ParkSourceClosureRecovery` to the existing poll queue,
with its existing 30-second execution timeout, retry policy, run identity,
pushed commit, tenant context and 120-second total scheduling/recovery bound.
The `source-closure-recovery-control-routing-v1` patch is evaluated in each
workflow so recorded histories retain their original agent-queue command.
The long assessment and agent activities remain on their original queues. A
bounded publication failure remains an actionable workflow failure rather than
evidence that the state publication ran: it cannot synthesize a PR, completion,
assessment, authority or a new retry allowance, and existing locked terminal
guards preserve any pushed result.

The final `EnqueueJanitor` operation is similarly a short detached scheduling
operation, not resource cleanup. New `AgentExecutionWorkflow` histories route
only that activity to the existing poll queue with its unchanged 10-second
execution timeout, three attempts, and a 120-second total scheduling/recovery
bound through `enqueue-janitor-control-routing-v1`. A bounded enqueue failure
is logged while normal cleanup ownership and the expensive container, service,
MCP and worktree activities remain on their existing agent route; it does not
claim cleanup completed or abandon the live owner.

Existing-PR completion stays a single agent-queue activity with its existing
finite deadline and retry policy (#5310). The activity derives its internal
budgets from the Temporal start-to-close deadline it is actually running
under, rather than stacking independent fixed timeouts: the conflict-repair
scope assessment request receives only the deadline remaining after a
deliberate publication reserve, every comparison read (assessment evidence
and update-summary evidence alike) is bounded by the request budget it feeds
and deducted from the shared deadline before that request is admitted, and
rejection publication runs only inside
what remains after a final stop reserve. An activity retry reuses the
persisted assessment bound to the exact pre-run, integration-base, and pushed
head SHAs instead of issuing another harness request, so retries add no spend.
The assessment and its durable persistence precede any PR publication, and the
typed `ConflictRepairScopeRejected` review stop is raised even when PR-body
refresh or comment publication is slow, exhausted, or unavailable; the
workflow then publishes that exact failure type through the existing
failure-marking and diagnostic-retention paths. No workflow-history structure
changes, so in-flight runs replay unchanged, and no completion-path work
moves to the bounded poll/control queue.

Startup patch retirement must retain SDK deprecation markers for quality-gate,
MCP provisioning and pre-clone proxy checks while open histories still contain
their original markers. Preserve the current activity sequence for newer,
unmarked histories. Runtime limits do not prove that Temporal executions closed.
Qualify retirement against actual open histories and preserve sanitized replay
fixtures for observed legacy command sequences.

Worker boot eagerly loads the Rails application before workflow execution.
Pre-Rails deployment identity capture loads the canonical trusted-measurement
registry before its child namespace, retaining the allowlist and typed
unknown-check error when Rails initializes its autoloader.
Workflow constant lookup must not enter Zeitwerk autoload synchronization under
the SDK determinism tracer. This changes no workflow commands or history.

Worker shutdown signals request cancellation and remove the readiness marker
from a normal Ruby thread. A watchdog starts before cancellation so a blocked
callback cannot prevent the forced exit. A repeated signal removes readiness
and forces exit. Signal traps avoid Ruby synchronization primitives, which
cannot run in trap context.

GoodJob still exists beside Temporal, but only for lightweight Rails job work.
Temporal owns the durable multi-step orchestration paths.

Agent execution rows move from `queued` to `running` when the queue admits the
Temporal workflow. Provisioning, setup, and preflight consume worker/container
capacity, so operators and capacity controls must see that work as active
rather than as ordinary waiting queue depth.

Queue admission uses a transaction and row locks, with unique indexes guarding
concurrent inserts. On a uniqueness violation, the admission transaction (or
its savepoint when nested) rolls back before querying for an existing active
run. Either the issue or the source PR can identify matching active work within
the project, including runs that reference different issue records for the same
PR. A matching active run is returned as a duplicate; otherwise the original
uniqueness error propagates for diagnosis. Failed admission rolls back any
enhancement-round accounting and does not enqueue queue processing.

Admission dispatch is immediate after the admission transaction commits.
Presentation broadcasts are noncritical to that handoff: a render failure is
contained at the `AgentRun` broadcast callback and logged with the persisted
run ID, allowing the activity to retain its runner-selection audit and enqueue
the existing `ProcessRunQueueJob`. A caller retry reconciles the original
queued row and re-enqueues that same processor; it never creates a replacement
row or consumes another admission allocation. Before a new admission, the
activity checks that migrations are current. A pending migration declines new
work rather than relying on a Rails health endpoint that may be unavailable
while a newly loaded execution path lacks its schema. Readiness inspection
covers every configured migration database through a connection-preserving
Rails API. It must retain the caller's tenant-bound connection and active
transaction, including deduplication and rollout locks.

## Human-input pauses and stale recovery

Stale recovery distinguishes a recoverable execution pause from a deliberate
`create_feature` clarification wait. A paused `create_feature` run carrying a
persisted clarification-round identity is owned by the human-answer flow, not
the stale-run detector: it remains paused regardless of age until that flow or
another explicit supported action requeues it. This run-owned identity remains
authoritative if another write temporarily drifts the issue's `paid_state`.
Other paused runs retain the bounded stale-recovery policy. If another stale
recovery path terminalizes a run carrying that identity while its needs-input
label and stored questions still exist, it restores the issue to `needs_input`
rather than orphaning the answer flow behind `failed`.

Each clarification round has a run-persisted identity embedded in its GitHub
comment. The identity is saved before posting. A retry or restarted workflow
first reconciles issue comments with that identity, then persists the local
needs-input state without reposting if GitHub already accepted the comment.
Answering clears the identity, allowing a later genuinely new round to post.
Run-start processing preserves that human-owned pause: a pending clarification
round blocks `create_pr` before it can overwrite the issue's state. Other run
goals may start, but leave that clarification-owned state unchanged. The
resumed `create_feature` run proceeds only after answer handling clears the
pending label and stored questions.

A successful `analyze_issue` pass that returns `sufficient_context: true`
also reconciles a stale `needs_input_questions` payload on the issue: the
analyzer's verdict is authoritative, and an old question that the human has
already answered should not block the follow-up `create_pr` queue. The
reconciliation in `AnalyzeIssueActivity#complete_run!` clears the stored
questions and the local needs-input label only when the verdict is positive,
so a genuinely unanswered `needs_input` round still trips
`CreateAgentRunActivity#clarification_pending?` and is rejected at queue
time (#4196).

The workflow's startup `CreateAgentRunActivity` call runs through the same
rescue path as later failures: a non-retryable application error (most
commonly `IssueAwaitingInput`) now writes a `failed` terminal status with
the actual rejection message before re-raising, so Temporal's terminal
failure no longer leaves the row stuck at `running` while
`StaleRunDetectorJob` repeatedly requeues the same blocked work. Cancellations
are re-raised unwrapped (no failed status write), and the existing cleanup
path continues to run via `ensure` (#4196).

## Queued-run resume diagnostics

Fresh and resumed startup share one result builder, including the persisted
TDD phase and runner identity; queued verification audits retain their existing
deadline field. This lets the existing workflow advance eligible
implementation runs to refactoring even when verification requires no commit.
Existing histories replay their recorded activity results; restored fields affect
new startup completions without changing the workflow definition.

Queued runs are resumed inside the existing `CreateAgentRun` activity before
any coding, container, or provider-runner activity is scheduled. The activity
keeps its existing 30-second start-to-close deadline and native retry policy.
It records a compact progress event before and after each local setup stage so
the last recorded start identifies an unfinished or timed-out dependency.
Events contain only stable IDs, Temporal attempt number, stage name, outcome,
and elapsed milliseconds; prompts, credentials, provider payloads, and
exception text are excluded.

Each stage rechecks the run's persisted resume-attempt ownership and terminal
state. The scheduler's pre-agent `running` state remains eligible alongside
`queued`, because queue admission marks the row active before this activity
performs setup. After Temporal accepts the workflow, provisioning bookkeeping
locks and reloads the run before merging metadata, preserving resume ownership
or terminal evidence written by an activity that has already started.
A later Temporal attempt supersedes an earlier one, and a
terminal run supersedes both. A superseded attempt raises a typed non-retryable
setup error instead of returning a successful activity result, so it cannot
advance the workflow to `RunAgent` or overwrite the newer terminal result. The
activity repeats that check immediately before returning its admission payload,
and `RunAgent` separately rejects an already-terminal run before starting
agent work.
Setup remains idempotent on retry: runner synchronization, marketplace
attachment, model selection, policy persistence, configuration assignment, and
strategy logging reuse their existing persisted records. This is an
observability and late-attempt fencing change; it neither moves work to a control pool nor
widens execution, retry, model, or authority budgets (#5356).

## Worker Capacity Model

Temporal worker configuration derives the minimum Active Record pool size from
the selected worker mode and activity-slot counts. Regular activities can
consume an additional database connection through heartbeat helper threads, so
pool sizing must account for both activity slots and heartbeat threads.

## Task-Safe Worker Quiescence

The selected protocol closes future reservations before waiting for exclusive
ownership of every already-issued workflow and remote activity permit. It uses
the installed SDK's public custom-slot callbacks; no hypothetical lifecycle
method or private bridge operation is required. The request is not an
acknowledgement. Only exclusive ownership of the complete affected role set,
with unchanged trusted boot identities, authorizes a stop.

Permits retain shared ownership from reservation through SDK release. New
blocking reservations wait cancellably after a request, while eager reservation
attempts return immediately. Notification callbacks never acquire an admission
fence after assignment and never publish readiness files. Existing fixed slot
counts, queues, task deadlines, retries and shutdown grace are preserved.

The capability covers Paid's registered workflows and remote activity boundary.
The unused fixed local-activity supplier remains unchanged. General local
activity, Nexus or additional worker configurations must not advertise this
capability without their own proven ownership protocol. Both poll and agent
roles, including sticky workflow polling and enabled remote eager admission,
require real SDK/server verification before TEMPORAL-ORCHESTRATION-021 can be
marked implemented.

The standalone updater uses a controller outside restarted services, with
serialized generation ownership, persistent fail-closed requests and
non-inherited lock descriptors. Timeout before acknowledgement aborts only the
caller's request without stopping workers; an interrupted acknowledged update
has an explicit recoverable generation, never a false success. The Bash caller
uses non-inherited control pipes. An optional bounded completion handshake keeps
the controller available until the caller reads the durable final outcome;
losing that caller never retains admission locks after completion. Unsupported
legacy workers and missing or ambiguous readiness defer before stop. A
controlled empty-workload maintenance bootstrap is separate from steady-state
adoption. The complete protocol, legacy preconditions and real verification
matrix are in [the quiescence decision](decisions/task-safe-worker-quiescence.md).

## Worker stall source boundary and dependency path

The observed 2026-11-26 poll stall (#5552) was a native lock cycle: Core
evaluates `permit.into_used` while holding the outstanding-activity map mutex,
which synchronously invokes the Ruby custom slot-used callback; concurrently a
Ruby activity thread records a heartbeat and, holding the GVL, waits for that
same map mutex. The SDK reactor and every Ruby thread can then wait forever.
The cycle exists in released SDK source shapes, so Paid pins a source build of
the Ruby SDK that releases the GVL while recording activity heartbeats
(`Gemfile`; remove the pin only after a released SDK contains the correction
and the operating-profile acceptance passes against that release). The pinned
build keeps the public SDK surface: no private bridge, no disabled heartbeats
or cancellation, unchanged custom slot suppliers, slots, pollers and
deadlines. The boundary acceptance runs the poll-role operating profile
(workflow slots 4, activity slots 2, pollers 4/2) with the application data
converter and the real `BaseActivity` periodic-heartbeat structure, in a
bounded subprocess so a deadlock is a failure, not a hang
([acceptance record](worker-stall-acceptance-2026-11-27.md)).

## Poll progress classification and bounded worker recovery

A process heartbeat proves only that a worker process lives, not that it polls.
`TemporalWorkers::ClassifyPollProgress` separates the two: it combines the
poll role's durable readiness observations, the persisted poll progress of
actively polling projects, and server-observed activity heartbeats into a
state — `progressing`, `long_task`, `stalled`, `no_server_work`,
`process_down`, or `unknown` — with its evidence. A worker classifies as
`stalled` only when its process is proved alive under a fresh inventory (a
fresh readiness heartbeat, or a locally readable role marker whose pid and
process start-time identity still match a live process) while no actively
polling project has fresh progress or activity heartbeats and at least one
poll workflow remains running. Server visibility failure is `unknown`; a role
whose readiness is absent, stale, or not locally verifiable never authorizes
stopping a worker, because unknown ownership must not become a force-stop.
For a verified `stalled` poll worker, bounded recovery is a single
admission-aware restart of the poll role only — through the rolling handoff
or the deployment role supervisor — which preserves workflow histories,
retry budgets, activity deadlines and the agent role. Cancellation, workflow
reset, retry renewal, force-stops and unverified repeats are explicitly
outside recovery; they remain operator decisions. The health check job
records the classification so operators see truthful worker-level state next
to the existing per-project workflow recovery.

## Health control routing alternatives

| Choice | Decision | Alternatives | Rationale |
| --- | --- | --- | --- |
| Existing poll worker for the bounded health activity | Selected | New worker process or larger agent slot count | Its activity registration and capacity already exist independently of long agent work. |
| Longer health deadline on the agent queue | Rejected | Existing poll worker | A queued check still supplies no endpoint observation and can discard completed work. |
| Task-safe worker quiescence | Two-stage request and reservation-to-release ownership through public SDK suppliers, subject to real verification | Activity-body locks; permit transfer after assignment; reader renewal without a request; shutdown as a reversible fence | Closing renewal lets outstanding poll and eager permits settle before exclusive acknowledgement. Unproven or legacy roles defer, and unknown supervisor state never proves absence. |

## Deferred Work

Operational choices such as deployment topology changes or Temporal Cloud
adoption are outside this brownfield backfill. This segment documents the
currently shipped self-managed Ruby worker model.

## PR scan delivery and polling health

New poll histories scan pull requests in bounded pages using an immutable local
issue-ID upper bound and an increasing cursor. SQL activation filters precede
an ID-only page lookup; at most ten candidate records reach authorization or
GitHub reads. Unauthorized candidates still advance the cursor. Periodic
activity heartbeats cover discovery and
authorization as well as signal collection. The workflow executes each page's
existing automation decisions and records poll progress after each PR handoff
and before requesting the next page. Notification inputs accumulate across
completed pages. Closing or deactivating an earlier PR cannot shift an offset
and skip later work. Newly synced PRs above the bound wait for the next cycle.
Rate-budget exhaustion, including a GitHub rate-limit exception during signal
collection, ends the pass after handing off already collected work;
PRs at and after the interruption are omitted from notification coverage.
a failed page remains an unavailable observation, never an empty healthy scan.
The scanner records a returnable page's diagnostics in one database transaction.
Diagnostics do not acknowledge delivery: an actionable decision remains eligible
for retry even if the activity completed locally but Temporal did not record its
return value. Only a no-action observation advances the unchanged-state scan
timestamp. After the ordinary lifecycle observes admitted or reconciled work,
that no-action optimization applies again. Existing admission deduplication and
finite budgets remain authoritative. An uncaught error or metadata write failure
rolls back the whole page; inbox cache invalidation follows the commit and cannot
turn a completed page into a failed handoff. No workflow command changes.
The `github-poll-pr-scan-pages-v1` patch preserves the unpaged command sequence
for recorded histories.
The `github-poll-pr-handoff-progress-v1` patch preserves recorded handoff
command sequences while new executions record progress between PRs.

The poll health checker considers both persisted step progress and the latest
server-observed activity heartbeat. A heartbeat within the existing project
staleness window prevents a restart even when a scan has not returned. Stale or
absent heartbeats retain existing restart behavior. Heartbeats do not extend
activity deadlines, retry budgets, or agent admission authority.

RunAgent periodic heartbeats use the activity task token through the worker
client's synchronous async-activity heartbeat RPC. This makes server rejection
and transport failure observable to the activity instead of relying on Core's
fire-and-forget heartbeat enqueue. The ordinary activity-context heartbeat runs
first so SDK cancellation stays responsive while the synchronous RPC uses a
bounded deadline. Delivery failure interrupts only the active container exec;
the provisioner signals that exec's process group through a separate container
exec. The shared container remains running so the finite activity retry can
reconnect to it and start the next attempt. Server pause and reset observations
leave the active exec running; only a cancellation request uses the existing
container-stop cleanup path.

Run-scoped heartbeat observations during preflight and post-run bookkeeping do
not enable main-output loop detection in those stages. Their heartbeat and
cancellation behavior remain active without re-scanning provider output.

## Local rolling worker handoff

The [operator walkthrough](../../guides/local-rolling-workers.md) covers
bootstrap, handoff and rollback.

`bin/dev-roll-workers` hands off between two separately supervised, immutable
Temporal worker generations. It operates on explicit poll/agent readiness
files, verifies live PID/start-time identities, the actual gate path/inode and
the replacement's source identity, then fences the old generation with the existing admission request
files. New workers may consume tasks while old admitted work finishes. The
command sends TERM only after every old admission lock is exclusively held;
it never cancels an activity or extends a retry or activity deadline.

Worker generations on the same control-plane machine share file-backed SDK
slot budgets for each role and task type. Durable pool UUIDs, configuration
identities and lease inode manifests prevent replacement files from creating
a second budget. Permits, including unused polls,
retain their shared budget lease until SDK release. Local activities can finish
while their parent workflow drains. This budget does not replace application
or physical execution-host admission. Replacement boot memory and database
connections still require operator capacity preflight.

Readiness files, metrics listeners, source directories and supervisor instances
must be distinct. The replacement must run a clean, fixed source revision and
use the same operating database and Temporal namespace. The operator explicitly
confirms workflow compatibility: this command does not introduce worker
versioning or authorize replay-incompatible workflow changes. Legacy workers
without shared-budget metadata require a one-time ordinary drained update.

A durable handoff journal owns drain requests and the pool until completion
or rollback, so a later handoff cannot strand an earlier generation. A timeout leaves the old
workers draining and the replacement serving; repeating the command resumes
that handoff. Rollback drains the replacement before reopening old admission.
The controller validates every victim gate before waiting on any gate or
reopening replacement admission, and revalidates gate identities and the
cohort before retirement. A replaced private regular victim gate blocks retirement. During forward drain,
the replacement may continue serving only after revalidating original boot and
process identities, both immutable sources, unchanged shared pool manifests and
lease identities, owned old fences, replacement readiness and the complete
cohort. The journal retains the gate blocker and pool ownership while the gate
stays replaced; old workers remain fenced and alive. Restoring the original
gate file clears the recorded blocker and resumes the ordinary drain. Shared
leases continue to bound both generations.
An unsafe gate, changed source, pool or owner still fences both generations.
Serving recovery alone does not authorize termination. Linux retirement recovery
additionally holds every current victim gate exclusively, verifies unchanged
boot/source/pool/process identities and owned fences, and reads every live
victim descriptor's kernel lock records with a visible shared-lock control in
the same PID and mount namespace. It repeats complete observations until the
numeric descriptor inventory is stable, so a permit that opens an unlinked
original gate after an initial inventory cannot authorize retirement. Any shared
FLOCK blocks retirement, including
locks on renamed or deleted gates. An unreadable, malformed or oversized record
or incomplete process visibility leaves retirement unavailable while a verified
replacement keeps serving. Descriptor enumeration follows Linux's numeric FD
cursor; an active permit retains its File until SDK release. Persistent fences
and exclusive current gates prevent newly assigned permits during observation.
The proof never substitutes an empty descriptor list or global /proc/locks scan
for lock visibility, changes a recorded gate identity, or authorizes a new
cohort. Retirement repeats all source/cohort checks and retains the existing
pidfd-bound, once-only termination intent across controller interruption.
Kernel contracts: [descriptor enumeration and fdinfo](https://github.com/torvalds/linux/blob/master/fs/proc/fd.c),
[per-file lock reporting](https://github.com/torvalds/linux/blob/master/fs/locks.c).

It records termination intent before signalling and never blindly repeats TERM.
Unknown process state, another controller's requests, changed source, changed
budgets or unsupported workers fail closed. Web and GoodJob updates remain
separate; Temporal handoff alone does not attest their adoption.

## Repository setup heartbeat coverage

CloneRepo keeps its periodic activity heartbeat active during bounded CodeGraph
initialization and installation. These optional commands can outlast the
60-second heartbeat deadline even while the container is working. The existing
180-second activity deadline, command deadlines, finite retries and cancellation
remain authoritative; a heartbeat reports activity liveness, not indexing
completion. Optimization failure remains nonfatal.
