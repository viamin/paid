# RDR-083: Host-Scoped Hardware Concurrency

## Metadata

- **Date:** 2026-11-29
- **Status:** Final
- **Owner decision:** Bart approved the proposed scope on 2026-11-29,
  reviewing SHA-256 `8af556ec44227db2d63215306b22ee6f6ab8a272564ba04df2b187da590ed3e3`.
- **Prior RDR impact:** Narrows RDR-048's cross-host user/project guardrails;
  separates RDR-043's hardware admission from tenant policy.
- **Implementation prerequisite:** Final RDR-083 and reconciled
  CONTAINER-RUNTIME design, EARS claims, and regression tests. Implementation
  is tracked in [#5913](https://github.com/viamin/paid/issues/5913).

## Problem

User and project concurrency settings protect a single execution machine, but
admission counts work across every machine. Three local reservations can deny
an otherwise eligible run on an empty Hetzner host. Increasing the shared limit
also permits more local work, weakening protection of the control plane.

The observed case is Claude trial 32757 in the development environment. Normal
admission returned `project_hard_ceiling` with three active project reservations,
while `hetzner-trial` had no active runs and approximately 8.1 GB available.
The project setting was three; two local agent runs and one local dependency
build consumed it. The trial subsequently became running after an agent ended.

## Recommendation and serious alternatives

Apply hardware concurrency to the selected execution host. Retain existing
cross-host policy ceilings independently, rather than capping a host limit with
an aggregated policy value and comparing that combined limit to one count.

| Control | Proposed scope |
| --- | --- |
| Docker physical capacity and host concurrency limit | All workloads on the selected host, across tenants |
| User `max_concurrent_runs` | That owner's work on the selected host |
| User `max_parallel_agents_per_project` | That project's work on the selected host |
| Tenant-imposed concurrency guardrail | Existing owner/tenant policy scope, across hosts; no new account aggregate semantics |
| Account create-PR concurrency | Account-wide across hosts |
| Deployment concurrency, requested-resource budgets, provisioning rate, and spend controls | Existing configured scopes |

The numeric user settings become inherited per-host limits without adding a
second set of settings. A Docker host's explicit limit can be more restrictive.
Auto mode continues to require conservative physical capacity evidence for that
host. Local physical observations never establish remote capacity.

Include dependency-build reservations in the host where they execute. Attribute
agents to their recorded resource host, then their planned host before
provisioning; retain conservative legacy-local attribution for rows with neither.
Tenant/owner/project filters remain in force when counting their work.

A local capacity denial must not exclude the entire owner or project from the
rest of a scheduler pass: another explicitly selected host may still admit work.
Global policy denials may retain their existing scope-wide exclusions. Keep queue
fairness accounting separate from hardware admission counts. Recheck and reserve
under the existing admission lock so concurrent starts cannot exceed a host limit.
Queue explanations and settings help text must state the scope of the binding
limit; operators must not need to infer it from a generic project denial.

| Alternative | Reason not selected |
| --- | --- |
| Raise the project limit | Also raises permitted local load; does not express machine boundaries. |
| Retain global user/project limits and add another hardware setting | Keeps the observed cross-host blockage and duplicates existing host controls. |
| Remove user/project limits entirely | Discards operator limits and permits avoidable contention on a shared host. |
| Make tenant quotas per-host too | Adding hosts would multiply policy entitlements and cost exposure. |

## Load-bearing assumptions

| Assumption | Status | Verification method and evidence | If wrong |
| --- | --- | --- | --- |
| User/project numeric settings are hardware controls | Owner approved the scope table and setting mapping | Confirm the scope table above against the settings UI and existing tenant caps | Keep ambiguous policy settings global and introduce an explicit hardware control instead. |
| Configured execution hosts represent separate resource pools | Verified for the local/Hetzner trial, not arbitrary aliases | Local ARM64 and remote AMD64 daemons are distinct; add same-daemon alias coverage before wider rollout | Aliases must share physical accounting; do not grant independent hardware budgets. |
| Every admission entry point knows its target host before a hardware decision | Queue, manual, Temporal, and native preparation entry points traced; operating adoption remains gated | Resolve explicit, recorded/planned, preferred, then configured default host; validate native preparation and reserved-headroom checks separately | Resolve placement first or fail closed; never interpret an absent host as unlimited capacity. |

## Prior-RDR impact

Override only RDR-048's statement that user/project concurrency always spans
hosts, for the two user hardware settings named above. Preserve its host
placement, fallback, compatibility, and tenant security boundaries. Preserve
RDR-043's conservative physical-capacity behavior and all cross-host tenant,
create-PR, spend, and deployment controls.

## Rollout guard

The owner accepted the scope; implementation proceeds in an isolated branch under
issue #5913. Operating adoption remains gated on host isolation and retained policy
ceilings, including native-build reservations. Preserve existing limits, native-build
inputs, active reservations, and receipt-specific resource accounting. Coordinate scheduler-code adoption with the native-build owner;
no worker restart while that operator holds its execution window.

## Minimum viable validation

1. Fill a project's local limit with agents and a dependency build. Deny another
   local start and admit its eligible Hetzner run when all policy gates allow.
2. Prove cross-host tenant, create-PR, deployment, spend, and rate gates still deny
   work at their configured ceilings; preserve tenant isolation in counts.
3. Cover planned-host attribution, legacy blank hosts, unavailable remote metrics,
   concurrent reservations, and two host aliases for one physical daemon.
4. In one scheduler pass, reject a local run yet consider an eligible remote run
   for the same project and owner. Retain fairness ordering and bounded scanning.
5. Exercise queue, Temporal, and dependency-build admission through their normal
   interfaces; verify that explanations identify host-scoped versus policy limits.
6. Record the actual remote Claude credential provenance, execution result, and
   physical cleanup separately from admission tests. Queueing alone is not a pass.

## LID handoff

- HLD: [Isolation by default and human authority](../high-level-design.md).
- Owning LLD: [Container runtime](../intent/container-runtime/container-runtime-design.md).
- EARS: [Container runtime claims](../intent/container-runtime/container-runtime-specs.md),
  particularly CONTAINER-RUNTIME-003, CONTAINER-RUNTIME-006, and the new
  CONTAINER-RUNTIME-059/060/061 claims.
- Finalization: Owner acceptance and the LID handoff are recorded above. The linked design and
  CONTAINER-RUNTIME-059/060/061 define implementation scope. Native reservation
  integration and alias regression evidence remain required before operating
  adoption; this record does not authorize bypassing capacity gates.

## Closeout and post-mortem trigger

The implementation owner records focused regression results and development
acceptance evidence at the tested revision. Investigate any cross-host
misattribution, local over-admission, or quota bypass before expanding rollout.
