---
parent: PAID
prefix: EXECUTION-ADMISSION
---

# Central execution admission

This is the delivery design under Final [RDR-084](../../rdrs/RDR-084-central-execution-admission.md).
Its architecture handoff is complete; implementation and operating acceptance
remain incomplete.
No reservation table, adapter, rollout flag or provisioning gate described here
is implemented by this design change. The [producer inventory](producer-inventory.md)
records the current gaps.

## One admission boundary

Paid owns the decision to start its work. An agent, image build, acceptance
suite, preview or maintenance operation must not acquire capacity through an
independent polling loop or provision resources without scheduler admission.
GoodJob and Temporal remain delivery and orchestration mechanisms; neither a
queued job nor a running workflow is itself permission to provision.

Extend the existing capacity and host-selection interfaces rather than adding
another scheduler. One coordinator, reached from the ordinary dispatch path,
selects eligible work and atomically reserves capacity under the existing
physical-host admission lock. All entry points, including public tools, web
requests, cron, workflow activities and operator CLI helpers, request work
through this boundary. Synchronous callers may wait for a bounded result; they
cannot start a second execution when the wait expires.

The contract supports these workload families:

| Family | Execution owner | Initial integration |
| --- | --- | --- |
| Agent execution and native validation | Existing `AgentRun` | Bridge existing queue/admission; preserve attempt and dispatch fencing |
| Review dependency image preparation | Existing `ReviewDependencyBuild` | First new queued consumer; preserve immutable manifest and single-attempt limits |
| Acceptance or verification environment | Typed suite/verification attempt | Future adapter; reserve the peak of all concurrent children |
| Preview, chat and knowledge execution | Existing session/task record | Future adapters; interactive does not imply an admission exemption |
| Resource-heavy maintenance or probes | Typed authorized operation | Future adapters; finite resource and execution profiles |
| Shared services and warm pools | Service/pool lifecycle owner | Explicit persistent or idle reservation; transfer ownership atomically on reuse |

These are design-supported types, not newly enabled execution capabilities.
Each needs a registered implementation, tests and normal rollout before use.
Unrelated operator or third-party Docker workloads remain observed overhead;
Paid does not acquire authority to cancel or resize them. Repository events
that start externally managed CI remain governed by that CI provider; an
explicit Paid workflow-dispatch operation needs a registered provider-domain
profile, without claiming control of the provider's physical machines.

## Interactive and background lanes

The scheduler owns three distinct capacity classes: the control-plane safety
envelope, an interactive pool, and background work. Interactive chat has a
protected host/profile budget and served worker slots; a queue priority alone
cannot provide memory after background work occupies it. Background admission
must leave the configured interactive and control-plane headroom available.
The interactive budget is bounded and tenant-fair, not an unlimited allocation
for every potential conversation or a hard real-time deadline guarantee.

A running chat workspace retains its measured allocation and declared growth
headroom while in use. Idle timeout/reaping releases verified stopped resources;
another message reusing that workspace does not reserve the same memory twice.
Text turns, workspace provisioning and tool-created children share this
accounting, even when they use different delivery queues. Reserve child peaks
or admit an extension before tool execution creates additional containers.

Worker-pool slots, provider concurrency and physical resources are separate
constraints. Define a supported interactive profile and host allocation, then
bound interactive bursts and preserve background progress through the shared
fairness policy. Background jobs cannot borrow protected interactive headroom
in the first implementation: reclaimable borrowing needs a separate proven
preemption/reclamation contract. No running background job is killed merely
because a chat arrives. Explicitly report saturation when the interactive
pool itself is full.

Current chat code does not establish this guarantee: ProcessMessageJob uses
default, ProvisionContainerJob uses low_priority, and ProvisionForChat's
2-GiB/one-CPU defaults are container limits rather than a shared reservation.

## Durable reservation and adapter contract

Introduce one durable logical execution reservation. Its source remains the
existing domain record; an image build must not masquerade as an AI agent run.
The reservation records account, project, requesting actor, canonical backend
or provider capacity domain, workload kind, approved resource profile and
version, immutable source/authorization identity, idempotency key, queue time,
priority/fairness inputs, admission expiry, admission generation, execution
handle, state and bounded defer/cleanup evidence.

Source ownership uses typed foreign keys for the initially supported owners,
with a database constraint requiring the source appropriate to its workload
kind. Adding an owner type requires a migration and registered adapter, rather
than user-controlled class names or arbitrary JSON owner references. Account,
project and actor relationships retain foreign keys and tenant validation.
Idempotency is unique within the source attempt/profile generation. It does
not merge unrelated attempts or renew consumed allowances.

The internal adapter interface supplies:

- source identity and existing authorization/eligibility checks;
- selected host constraints, a reviewed resource profile and bounded queue age;
- immutable attempt identity, execution deadline and finite retry policy;
- dispatch through its existing job/workflow, plus idempotent cancellation;
- resource ownership observations and proof that cleanup has completed.

Register adapters in trusted application code. Public requests select a
supported operation and profile; they cannot provide arbitrary commands,
claim arbitrary resources, choose another tenant's source, or nominate an
unregistered class. Unknown kinds, resource dimensions or backend capabilities
are unavailable, rather than zero-cost work. Profile changes create a new
reviewed request generation after the old claim settles.

Keep the reservation separate from `ExecutionResourceLedgerEntry`: admission
records permission and promised capacity before creation; the resource ledger
records actual provider resources through verified cleanup. A terminal job
status is not proof that either reservation or resources can be released.

## Profiles and accounting

Reuse `Capacity::RequestedResources`, `Capacity::RunAdmission`, infrastructure
limits and backend observations. Local profiles declare CPU, memory, writable
storage and logical concurrency units. Execution duration and PID limits remain
part of the execution profile. Remote job providers use their actual supported
quota/cost/capacity domain; unavailable physical metrics cannot be replaced by
local Docker headroom. Additional dimensions require an explicit capability
and accounting implementation before a profile can request them.

A multi-container suite reserves its simultaneous peak, including its app,
database, runner and sidecars. Sequential phases use the maximum simultaneous
envelope, not the sum of every phase. Shared services have one owning
reservation, with explicit usage references; consumers do not each charge or
release the same service. Host control-plane safety overhead remains distinct
and is applied once. Profiles must also cover attributable daemon/provider
work outside a guest container, such as image pull, commit or push. A guest's
memory limit does not constrain those operations. Unsupported or unbounded
provider overhead prevents that adapter from claiming safe capacity.

Admission uses measured available memory and the remaining growth of existing
allocations: `max(reserved - verified observed usage, 0)`. It counts each
pending promise and running allocation once. Candidate admission excludes
only that candidate's existing pending claim; it does not exclude another
execution or add already-used memory to free capacity. Missing or unowned
observations retain the full corresponding reserve.

CPU/disk budgets, owner/project/global concurrency, host scope, provisioning
rates, spend and storage guards continue to apply. A three-GiB image build uses
its three-GiB profile, not an agent's default four-GiB estimate. Diagnostics
separate physical free space, control-plane overhead, pending promises,
running growth headroom, observed usage and the exact denial reason.

## Scheduling and headroom accumulation

A valid request is persisted as pending even when capacity is presently full.
Queueing is not a failed build attempt. Recheck authorization, profile, source
identity, flags, host compatibility and budget before creating a pending claim
and again at admission. Ineligible or unsupported work does not hold headroom.

Select the capacity class first: background promises cannot consume protected
interactive or control-plane headroom. Aging a background request does not
promote it into the interactive class. Use the existing account/project
fairness policy and explicit operator priority bands within each class. A producer cannot assign itself a privileged
priority. Within a band, preserve queue age and deterministic identity order.
Once the scheduler selects a fitting-profile request that needs capacity to
drain, its bounded pending claim protects the required headroom from later
same-or-lower-priority starts on that host. Other work may use the remainder.
The earmark protects the required logical execution slot in each applicable
user/project/account/global context as well as physical resources. A later
small agent must not consume the last project slot merely because it fits the
remaining memory. These promises do not raise a concurrency ceiling and are
excluded only for their own candidate at final admission.
Running work is not preempted. Another physical host remains eligible.

Persisted requests do not all earmark memory immediately. The coordinator
selects at most one headroom-accumulation claim per host/class, while other
requests retain visible queue positions without multiplying that claim. The
first image profile permits at most one admitted/running image globally,
retaining the existing pilot limit, and a maximum one-hour pending claim. This is a
profile-specific ceiling, not a universal maintenance lease. The scheduler
must show any higher-priority work delaying it. Other profiles need their own
reviewed bounds and fairness tests; no workload family receives permanent
priority over agents. Expiry releases an unstarted promise and reports the
reason. Only an explicit authorized request can renew an unconsumed request;
cron and duplicate delivery cannot silently extend its original expiry.

A single atomic claim transitions pending to admitted and queues its transport
job after commit. Reservation and dispatch identity survive a lost response.
A periodic bounded reconciler redelivers an admitted-but-undispatched attempt
without another allocation or execution authority. If enqueue fails, preserve
the same request with an inspectable state and retry through that reconciler.
Avoid depending on a low-priority job to acquire capacity after agents have
already consumed it: the scheduler owns admission before execution delivery.

## Provisioning enforcement and children

An admitted execution receives a fenced internal permit binding reservation,
generation, source attempt, host and profile. Backend create/start APIs and
non-Docker execution adapters verify it before provisioning. The permit is
revocable authority held by the scheduler, not an unauthenticated label or an
operator-supplied boolean. A replayed job or late old workflow cannot create
resources after its reservation has settled or moved to another generation.

Child resources bind to the parent permit and resource ledger. Creation checks
the aggregate peak against the admitted envelope. An extension is another
atomic admission decision; no child is created while the extension waits.
Pool handoff transfers an existing allocation under the same host lock instead
of counting it twice or freeing it between owners. Resuming a retained stopped
container also requires a current admitted claim.

Tests that merely check a top-level queue must not establish enforcement.
Cover raw local/remote/Swarm backend creates and starts, runner paths, shell/CLI
helpers and child creation. A future unregistered production call must fail a
provisioning-conformance inventory or be rejected by the backend permit gate.
This governs Paid's code paths; it is not a sandbox against a privileged
operator calling the Docker daemon directly.

## Lifecycle, release and recovery

States are requested (queued without a claim), waiting (scheduler-selected
headroom claim), admitted, running, cleanup-pending, released, expired and
cancelled. Both unstarted queue states retain their finite request deadline. Pending expiry or cancellation is safe only when no provision
intent exists. Admission and cancellation serialize with dispatch; one wins.
When shared selection changes within a host and capacity class, the displaced
unstarted waiting image returns to requested without renewing its expiry.
Admitted or running work and unresolved creation intents retain ownership.
Expired running leases move to reconciliation and retain the owned-resource
budget until absence or stopped/cleaned state is verified. They do not become
free memory just because their heartbeat or application status is old.

Cancellation, owner deletion, authorization revocation, source/profile changes,
job crashes and worker replacement preserve the original attempt and audit.
Cleanup and reconciliation are idempotent. A source timeout does not grant a
new build, reset a validation budget or authorize replacement coding. Keep a
fence/tombstone against late work after a safe release.

The review-image adapter reconciles at most two expired or cleanup-pending
owners per maintenance pass, outside the admission lock. Each owner gets at
most three automatic cleanup attempts, at least one minute apart; uncertain
resources remain charged after exhaustion for explicit reconciliation. The
maintenance job has a sixty-second ceiling and never starts replacement work.
Cleanup does not require a deleted request actor's execution authority.
A failed, completed attempt with a known container can reconcile while its
original execution clock is still live. A name-only unresolved creation intent
keeps ownership; an absent observation before that deadline cannot release it.

Status, cancellation, cleanup, resource reconciliation and the admission
coordinator execute within a documented control-plane envelope with reserved
execution slots. They must remain usable when workload capacity is full.
Control-plane jobs are registered as such; a metadata classification cannot
create containers or execute an unbounded test/compile command. Heavy host-only
work needs an admitted, enforceable worker/process envelope; shared Ruby thread
placement is not a per-job memory limit. Bootstrap is an explicit installation
or recovery operation with a fixed system envelope, not a runtime bypass. Its
deployed services must be reconciled into central system reservations before
workload admission is enabled. Missing or mismatched bootstrap accounting
blocks new workloads; runtime jobs cannot select the bootstrap classification.

## Visibility and API parity

Use one queue/admission read model for agents and other executions. Show source,
kind, host, owner, profile, age, expiry, pending/running resources, blockers and
cleanup state with tenant-scoped visibility. Public tools and UI expose the
same authorized inspect, request and cancel actions; cancellation never edits
history to make failed work appear successful. Notifications distinguish
capacity wait, unsupported capability, revoked authority and failed execution.

## Delivery and rollback

First prove the shared reservation/accounting contract with the agent bridge
and image adapter. Then migrate and prove every producer in the inventory.
Code/job/bootstrap classifications must also be audited before claiming full
central control. Broader acceptance/maintenance delivery remains tracked in
issue #5520; #6152 owns the first image consumer.

Use a default-off central-admission rollout guard and adapter readiness checks.
During migration, report uncovered paths explicitly. In strict mode, an
unmigrated workload is unavailable; there is no implicit direct-provisioning
fallback. Do not enable strict mode globally before the required producers,
cleanup consumers and command-line entry points are ready. Rollback stops new
admissions while preserving active permits, resource cleanup and compatible
late-delivery handling; it must not re-enable off-cycle creation silently.

The conformance preflight is a read-only inventory of the current producer
families. It distinguishes registered source-tested adapters from unknown or
unavailable families, checks its tracked source paths for drift, and requires
an operating receipt for every family before reporting strict activation as
available. The preflight does not mutate feature flags, workers, capacity,
credentials, reservations or resource ownership.

`bin/rails execution_admission:producer_conformance` is the preflight's entry
point. It prints a receipt naming every family with its owner and
verification state, the registered paths that vanished, the container-creating
paths that no family registers, and whether strict activation is available. CI
runs the task before the shard matrix and `bin/ci` runs it locally, so source
drift and an unregistered producer fail the build instead of waiting for a
reviewer. A textual scan cannot prove a negative; a producer that creates
containers through an unregistered API still needs a new family row.

The only operating environment is the development container. Source tests,
recorder-owned operating acceptance and deployment/adoption are separate
claims. This document does not authorize a worker restart, operating flag
change, reservation renewal or extra image attempt.
