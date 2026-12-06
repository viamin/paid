# RDR-084: Central Execution Admission

## Metadata

- **Date:** 2026-12-06
- **Status:** Accepted
- **Owner decision:** On 2026-12-06 the owner explicitly accepted PR #6153 at
  `597af8865798005a4cbae4dbdda3531638989010` with “i accept that revision”.
  This records acceptance of that recommendation and linked design; it does
  not claim implementation, Final handoff or operating activation.
- **Prior RDR impact:** Extends RDR-043's agent admission to Paid-owned execution
  types; preserves RDR-083's host/quota distinction and RDR-060's physical
  resource ledger. Chat and maintenance feature-authority gates remain separate.
- **Related work:** [#6152](https://github.com/viamin/paid/issues/6152) owns the
  image consumer; [#5520](https://github.com/viamin/paid/issues/5520) retains the
  broader pending acceptance/maintenance outcome.

## Problem

Paid schedules agent runs, but other paths can create resources directly or
attempt their own capacity admission. Approved image builds race the dispatcher
for a short-lived gap. Chat, probes and acceptance helpers can be invisible as
pending demand. Observing their memory after creation does not give the
scheduler control of when they start.

The owner also needs low-latency chat to remain usable while background work
is busy. Queue priority alone cannot provide memory for an interactive request
once background jobs have consumed the host.

## Recommendation and serious alternatives

Use one scheduler-owned reservation and admission boundary for Paid executions,
with registered workload adapters and three capacity classes: control plane,
interactive and background. Retain GoodJob/Temporal as delivery mechanisms and
existing backend/resource interfaces. Require a fenced admission permit at
provisioning, including child creation and retained-container restart.

Start with the agent bridge and image adapter; migrate the complete producer
inventory before claiming universal control. Future kinds use the same
ownership, profile, accounting and lifecycle contract. They do not acquire
execution authority merely by being representable.

| Alternative | Assessment |
| --- | --- |
| Keep independent admission loops with a shared mutex | Reproduces the observed refill race; no durable pending demand or common fairness |
| Put builds on a higher-priority GoodJob queue | Orders job delivery but neither reserves physical headroom nor controls other provisioners |
| Treat all work as an `AgentRun` | Reuses queue state but conflates non-agent lifecycles, attempts, permissions and UI; native validations already using AgentRun stay bridged |
| Extend the physical resource ledger to mean future capacity | Conflates permission before creation with resources that may still exist after a job ends |
| Introduce a new orchestrator or general command-job framework | Duplicates existing delivery, policy and runner capabilities; unnecessary for central admission |

## Load-bearing assumptions

| Assumption | Status | Verification/evidence | If wrong |
| --- | --- | --- | --- |
| Existing policy/accounting interfaces can remain the authority | Source-supported | `Capacity::RunAdmission`, `RequestedResources`, `AdmissionSnapshot`, backend observations; producer inventory at `4fb188825` | Change the adapter boundary before implementation; do not fork policy |
| Container creation can be fenced across every Paid producer | Pending decisive proof | Local/remote/Swarm, direct-start, child and CLI conformance cases in the validation plan | Strict-mode rollout cannot be Final/complete with a bypass |
| Interactive headroom can coexist with bounded background progress | Pending decisive proof | Saturated-host simulation with interactive bursts, pending build and expiry/fairness cases | Revise the lane policy/profile bounds before activation |
| Existing workflows can adopt permits without unsafe replay changes | Pending per-path proof | Actual legacy-history replay, dispatch-loss and late-delivery tests for each affected workflow | Keep that adapter unavailable until its compatibility path is proven |

## Prior-RDR impact

RDR-043's observation, guardrails and resource profiles remain authoritative;
this extends the set of work admitted through them. RDR-083's host-scoped
hardware limits and cross-host tenant quotas remain distinct. RDR-060 continues
to own provider-resource tracking and cleanup; a reservation does not replace
it or certify its unfinished integrations.

No new chat inference mode, credentials, arbitrary native tool authority or
maintenance feature is enabled. RDR-064 and RDR-075 retain their own decision
and implementation prerequisites. The proposed interactive lane protects
supported existing chat paths without bypassing those feature gates.

## Rollout Guard

This PR is docs-only: no schema, runtime flag or scheduling behavior changes.
The implementation proposal is a default-off central-admission guard, registered
adapter readiness and strict backend permits, as described by the LLD. Existing
image preparation/selection flags remain separate and are not enabled here.
Rollback blocks new converted work and preserves ownership/cleanup; it must
not restore hidden direct provisioning silently.

## Minimum viable validation

Before activation, demonstrate agent/build competition on one host: an approved
pending build obtains its declared capacity as agents drain, without new
admissions taking its earmarked headroom or changing limits. Add concurrent
admission, enqueue-loss, cancellation, expiry, stale metrics, another-host,
wrong-tenant and verified-cleanup cases. Prove saturated background work leaves
the configured interactive and control-plane lanes usable without starving
background progress.

Conformance must enumerate and exercise every create/start producer, including
children, pools, operator acceptance helpers and unsupported backends. Reject
missing/stale permits at the final provisioning boundary. A smaller image-only
suite is not proof of universal scheduler control. Distinguish source tests,
legacy history replay and a bounded operating demonstration.

## LID handoff

- HLD: [capacity and orchestration boundary](../high-level-design.md).
- LLD: [central execution admission](../intent/execution-admission/execution-admission-design.md).
- EARS: [EXECUTION-ADMISSION-001–011](../intent/execution-admission/execution-admission-specs.md).
- Inventory: [current producers and gaps](../intent/execution-admission/producer-inventory.md).
- Implementation prerequisite: **Blocked by Final RDR-084 and reconciled
  execution-admission HLD/LLD/EARS claims.** Filing or merging this proposal
  does not satisfy that prerequisite. #6152 remains open for delivery.

## Finalization record

Not Final. Exact-revision owner acceptance is recorded above. The following
handoff review resolves the design boundaries; decisive feasibility validation
remains outstanding. No implementation or operating eligibility is claimed.

- **Contradictions:** Delivery priority cannot reserve physical resources, so
  the LLD requires both protected headroom and served worker slots. Admission
  permission and the physical ledger remain separate. Non-agent work keeps
  its typed owner instead of acquiring an artificial AgentRun. The HLD and
  container-runtime links retain their unimplemented status until Final.
- **Assumptions and proof:** The source inventory and the existing explicit
  resource-profile override establish the reusable policy boundary. The
  isolated feasibility experiment checks backend interception and lane
  accounting alongside complete existing admission and replay files. Its
  results must include the experimental file itself; discovering a file or
  passing only the existing tests is insufficient. Reference-model success
  will not establish application integration or operating coverage.
- **Pairwise reconciliation:** RDR-043 owns capacity observations, guardrails
  and reviewed profiles; RDR-084 extends their consumers without replacing
  them. RDR-083 owns canonical host scope and cross-host quotas; neither is
  narrowed. RDR-060 owns physical-resource tracking and verified cleanup;
  admission cannot release a live resource or claim its unfinished coverage.
  RDR-064 and RDR-075 continue to govern feature and maintenance authority;
  a capacity permit grants neither. The execution-admission LLD owns the new
  coordination and permit boundary, while those records retain their existing
  policy, resource and authorization contracts.
- **Replay boundary:** Initial image delivery uses its existing GoodJob owner.
  Agent permits can be resolved inside the existing activity/provisioning
  boundary from the AgentRun identity, without changing workflow commands.
  Any adapter requiring a workflow change must supply its own patch guard and
  saved-history replay before activation; this handoff does not certify it.
- **Proportionality and delivery scope:** This is a reversible, default-off
  cross-component foundation with material authority impact. Owner review of
  the exact recommendation, a producer inventory, policy/source binding,
  isolated feasibility checks and explicit cross-RDR reconciliation precede
  delivery. EARS tests, concurrency and failure injection, per-producer
  conformance, rollout and operating acceptance remain delivery obligations.
  The first image/agent slice cannot establish universal central control.

The recommendation accepted at `597af886` is unchanged. Pending validation
checks the feasibility of that decision; it does not substitute narrower
requirements or mark EXECUTION-ADMISSION claims implemented.

## Closeout and post-mortem trigger

The delivery owner must bind each EARS claim and producer row to code, tests,
rollout and operating evidence. #6152 cannot close merely because the design
or another workload ships; #5520 retains its broader acceptance criteria.
A Paid-created resource lacking an admitted owner, an admission-related OOM,
unsafe early release or interactive starvation triggers a focused post-mortem.
