# RDR-087: Coordinate dependency changes through verified runtime adoption

## Metadata

- Date: 2026-12-11
- Status: Accepted
- Owner decision: Accepted in the interactive owner review on 2026-12-11,
  [PR #6297 revision `66f4e39ebb`](https://github.com/viamin/paid/pull/6297/commits/66f4e39ebb1954a91a4677e1d6863028034bc004).
  Authorized scope: the four disposable qualification tasks #6285–#6288.
  Implementation and operating upgrades remain blocked pending Final handoff.
- Scope: Paid itself and repositories managed by Paid, through the same system.
- Prior RDR impact: RDR-020, RDR-022, RDR-075, RDR-077, RDR-078 and RDR-086;
  see below.
- Tracking epic: [#6282](https://github.com/viamin/paid/issues/6282).
- Decision and delivery dependencies: [issue tree](../intent/coordinated-upgrades/coordinated-upgrades-issue-tree.md).
  Implementation is blocked by [#6284](https://github.com/viamin/paid/issues/6284)
  and the Final, reconciled HLD/LLD/EARS handoff.

## Problem

Dependency PRs cover only part of an upgrade. Runtime pins span files and images;
service declarations live in Paid's database; one configured service can serve
several projects and have host-specific runtimes. Source can be current while
workers, databases or images remain old. Independent upgrades can also produce
an incompatible combination despite individually successful checks.

Paid needs an owner-controlled path from discovery to verified use. Both routine
and security updates must be opt-in, and security updates must support complete
automation rather than stopping permanently at PR creation or manual deployment.

## Recommendation and serious alternatives

Introduce one tenant-scoped upgrade lifecycle with independent routine/security
policies and separate source-integration and runtime-adoption evidence. Keep the repository updater choice open until a bounded comparison of Paid
agents with existing package tools, Dependabot Core and self-hosted Renovate.
Use Renovate as a product reference, not a selected dependency. Require no paid
service or commercial license; execution still consumes infrastructure and agent
budgets. Avoid building another general package-manager implementation.
Paid owns shared-service consent, compatibility groups, validation, scoped merge
delegation, rollout and recovery. Existing package tools and Paid's pin registry
remain reusable capabilities rather than a second autonomous updater.

| Alternative | Decision and rationale |
| --- | --- |
| Dependabot alone | Retain where chosen, but it does not own Paid's service records or operating adoption. |
| Renovate alone | Candidate for repository work only; it cannot establish consumer consent or migrate a running database. |
| Paid agents with existing package tools | Candidate: fits existing execution, but must prove repeatable discovery and edits within bounded cost. |
| Dependabot Core | Candidate: reusable dependency-update machinery; qualify coverage and integration effort. |
| Updatecli | Compare for custom runtime/image pins; do not assume it should own every ecosystem. |
| A complete native Renovate replacement | Reject: unnecessary ecosystem/parser maintenance and duplicated supply-chain work. |
| Unattended image refresh | Reject: a new tag or image does not establish compatibility, data safety or successful adoption. |
| Independent feature for Paid's own upgrades | Reject: use the same records and policy, with a separately qualified self-adoption executor. |

Progressive delegation has five endpoints: off, report, prepare PR, merge, and
adopt. Routine and security tracks select endpoints independently. A project can
therefore request routine PRs while fully automating qualified security fixes.
There is no permanent rule that security majors require a human: an explicitly
delegated, qualified migration can run automatically. Missing capability or
evidence remains a visible technical stop, not permission to weaken checks.

## Owner review decisions

The owner selected these directions during the interactive review:

- Compare updater approaches before selection; require no paid service or
  commercial license.
- Configure routine and security automation endpoints independently.
- Require service-owner authorization and every affected project's consent for
  shared-service mutation.
- Default to zero acknowledged-write loss; any loss allowance needs separate
  explicit authorization.
- Permit delegated major security upgrades only with qualified compatibility,
  migration and recovery.
- Include Paid self-adoption through the same system, requiring an independently
  surviving executor and journal before enablement.
- Deliver progressively, with exact coverage and visible unsupported transitions.
- Permit urgent security work to skip routine batching, release-age delays or
  maintenance windows only under explicit owner delegation; preserve validation,
  authority, data guarantees and resource limits.

After these choices were recorded, the owner selected “Accept and authorize
qualification” for revision `66f4e39ebb1954a91a4677e1d6863028034bc004`.
This record changes status only; load-bearing assumptions remain pending and
no feature activation, operating mutation or implementation is authorized.

## Load-bearing assumptions

| Assumption | Status | Verification method and evidence | If wrong |
| --- | --- | --- | --- |
| Existing repository tools cover the core manifest/runtime/image sources without log scraping | Pending | Compare the three updater paths on identical Ruby, Node, Docker Compose, Actions and runtime fixtures; record coverage, repeatability, supported interfaces, isolation, cost, licensing and maintenance burden | Narrow supported managers and keep gaps visible; reject unsupported internal APIs and paid-service requirements |
| Shared-service scope can be identified and fenced against new consumers | Partly established | `ServiceContainer`, `ProjectServiceContainer`, host-runtime identities and in-flight run references exist; prove join/provision/adoption races in the devcontainer | No shared mutation until the missing consumers or admission fence are resolved |
| Scoped upgrade delegation can preserve existing merge and platform authority | Partly established | The [qualification record](../intent/coordinated-upgrades/upgrade-authority-qualification-6286.md) exercises merge-off/phase stops, forged security labels, revocation and tenant-owner versus platform-operator separation against a disposable model and retains the interleaving and authorization receipts; it names the six product gaps that keep the assumption unproven | Do not enable automatic merge/adoption; revise the policy integration before Final |
| Data-preserving automatic service transitions can be qualified | Pending | Restore/migrate disposable fixtures, validate writes through failure injection, and prove a same-major PostgreSQL security rollout with zero accepted write loss | Report unsupported transitions; never advertise generic automatic migration |
| Paid's control plane can recover when its own DB or Temporal is unavailable | Pending | Qualify an executor and durable journal outside the affected services; exercise crash/restart through RDR-086's bootstrap boundary | Keep self-adoption disabled, including security self-adoption, until proved |

These are design prerequisites, not claims that the proof or runtime capability
already exists. Owner agreement may accept the direction, but pending decisive
assumptions prevent Final status.

## Prior-RDR impact

- **RDR-020:** retain account ownership, image restrictions, runtime isolation and
  active-run references. Add explicit upgrade authority and a drain fence; a
  project association alone never authorizes shared-service replacement.
- **RDR-075:** maintenance investigation remains report-only. Source mutations,
  merges and operating changes use separately authorized upgrade phases.
- **RDR-077 / RDR-078:** reuse phase identity and bounded same-work repair. Their
  current continuation endpoints do not grant deployment. Add separate explicit
  runtime-adoption delegation, and enforce upgrade-specific stops even when a
  project's ordinary auto-merge policy would proceed.
- **RDR-022 / auto-merge-strategy:** the shipped merge-mode contract governs
  and RDR-087 narrows it only by proposing a new narrow project mode. The
  owning LLD is
  [auto-merge-strategy](../intent/auto-merge-strategy/auto-merge-strategy-design.md)
  with its `AUTO-MERGE-*` claims; RDR-087 adds no merge authority of its own.
  Propose an explicit `policy_scoped` project mode for qualified upgrade
  plans. Existing `off` still denies automatic merge. Enabling automatic
  security merge must explicitly change that setting or use an already
  adequate mode; it must never set ordinary PRs to `all` implicitly. Repository
  protections and concrete human-only holds remain independent.
- **RDR-086:** consume its source/adoption separation and bootstrap requirements;
  do not treat its proposed drain capability as shipped. A legacy post-merge
  self-update must not bypass an upgrade plan's adoption authority or ordering.
  Final handoff must reconcile the two proposals pairwise.

## Rollout Guard

Docs-only now. A proposed `coordinated_upgrades` capability is default-off, with
separate account rollout, project opt-in and service-owner adoption consent.
Enabling a rollout flag does not opt in projects or start work. Routine and
security policies begin off; no existing Dependabot, project or service settings
are rewritten on installation. Partial implementation exposes only qualified
capabilities, with full automation unavailable until its entire path passes.

## Minimum viable validation

Before Final, authorize small disposable qualification spikes: compare updater
paths on identical core fixtures without publication and record the selected path
and its evidence;
exercise shared-consumer admission fencing and scoped merge/operator authority;
and rehearse a PostgreSQL recovery recipe plus an independently journalled
control-plane handoff on isolated resources. Retain exact tool versions,
fixtures, results and failure evidence. These establish feasibility rather than
requiring the completed feature before its architecture can be accepted.

Implementation acceptance then exercises the complete lifecycle for both a
managed project and Paid's qualified local target, including crash recovery and
security recheck under the owning LLD. Each adoption backend remains unavailable
until its own transition proof exists. The local devcontainer is the only
operating acceptance environment today; no spike affects its operating services.

## LID handoff

- HLD: [proposed coordinated upgrades](../high-level-design.md#proposed-coordinated-upgrades).
- Owning LLD: [coordinated upgrades](../intent/coordinated-upgrades/coordinated-upgrades-design.md).
- EARS: [proposed claims](../intent/coordinated-upgrades/coordinated-upgrades-specs.md).
- Implementation prerequisite: Blocked by Final RDR-087 and merged owning EARS
  claims; self-adoption also depends on the verified RDR-086 handoff/bootstrap.

## Finalization record

Owner acceptance is recorded above. Final remains pending tool-interface
qualification, stateful recovery proof and pairwise authority reconciliation.
The accompanying LLD/EARS are provisional review material, not accepted runtime
contracts. Before Final, record evidence for each assumption and reconcile
pairwise with every affected record named under Prior-RDR impact — RDR-020
(service ownership and drain fence), RDR-022 (project merge-mode delegation),
RDR-075 (maintenance investigation), RDR-077 and RDR-078 (phase identity and
bounded repair authority) and RDR-086 (self-adoption) — stating for each which
contract governs, whether either side is narrowed or overridden, and where the
owning LLD lives, under the
[future RDR contract](future-authoring-contract.md).

## Closeout and post-mortem trigger

Close implementation criteria only against declared manager/actuator coverage
and real adoption receipts. A data-loss event, unauthorized consumer impact,
incorrect security-clear claim or control-plane recovery failure requires a
post-mortem before re-enabling the affected automation path.

## External grounding

Renovate supplies [ecosystem managers](https://docs.renovatebot.com/modules/manager/),
[package rules and security-update configuration](https://docs.renovatebot.com/configuration-options/#vulnerabilityalerts),
and [conditional automerge](https://docs.renovatebot.com/key-concepts/automerge/).
These are product references, not a decision to integrate Renovate. Compare
[Dependabot Core](https://github.com/dependabot/dependabot-core) and Paid agents
with existing package tools for repository work, and
[Updatecli](https://github.com/updatecli/updatecli) for custom pins. Evaluate
security inputs separately, including [OSV-Scanner](https://github.com/google/osv-scanner)
and [Syft](https://github.com/anchore/syft)/[Grype](https://github.com/anchore/grype);
choosing an updater does not establish vulnerability coverage or safe adoption.
