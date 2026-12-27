---
parent: PAID
prefix: UPGRADE
---

# Low-Level Design: Coordinated Upgrades

> Provisional LID handoff, 2026-12-11. RDR-087 is Accepted, not Final;
> detailed contracts remain subject to qualification. Not implemented.
> Decision: [RDR-087](../../rdrs/RDR-087-coordinated-dependency-and-service-upgrades.md).
> Claims: [proposed EARS](coordinated-upgrades-specs.md).
> Mode: Full. Version: 1.3.0.

## Purpose and scope

Keep Paid itself and opted-in managed projects current through one upgrade
lifecycle: discover, coordinate, prepare, verify, merge, adopt, observe and
recover. A merged PR and a verified running version are separate milestones.
For a library-only change, adoption follows the configured application release
path; it is not inferred from the dependency lockfile.

Inventory covers application dependencies and lockfiles, language runtimes,
frameworks, Git/source and vendored dependencies, build tools, base images,
Compose and CI services, service declarations in Paid, and their concrete host
runtimes. Image SBOMs expose OS-package vulnerabilities behind otherwise current
tags. Unsupported extraction, advisory or adoption coverage remains visible.
Installed agent CLI/Bun versions remain owned by agent-harness contracts.

Paid is enrolled as a normal project plus explicitly owned deployment targets.
It receives no implicit broader credentials, bypass or default enablement.
Its Compose PostgreSQL/Redis/Temporal instances are deployment targets, not
assumed to be the similarly named project `ServiceContainer` records. Shared
version constraints do not merge their physical identities or ownership.
Repository/account ownership alone never grants control-plane adoption: each
platform target requires an independently authorized operator execution binding.
Tenant plans remain account-bound, and platform scope never exposes another
account's inventory, credentials or plan actions through a project view.
There is no production deployment today; the devcontainer is the initial
operating acceptance target, with future deployment backends qualified separately.

## Domain and responsibility boundaries

| Concept | Responsibility |
| --- | --- |
| Inventory snapshot | Observed revision/configuration, dependency identity and occurrences, artifact/digest, actual runtime identity, consumer bindings, coverage and observation time. |
| Upgrade policy | Explicit owner consent: scope, independent routine/security endpoints, allowed sources/ranges, validation, budgets, schedules, availability and data-loss limits. |
| Upgrade plan | One versioned compatible target set, exact source/configuration inputs, affected consumers, advisory evidence, authorizations, work links, steps and recovery requirements. |
| Step receipt | Attributable result bound to plan version, exact commit/artifact/runtime, executor identity and time; unavailable and skipped are distinct from passed. |

Use existing account/project settings and service ownership for policy; do not
build a generic rules engine. Persist plan and receipt state with tenant and
project/service constraints. Reuse canonical maintenance findings for discovery
where applicable, but a report-only maintenance run never mutates repositories
or services. Source repair remains ordinary authorized PR work.

A dependency identity includes ecosystem, source/registry, name and qualifiers.
Occurrences identify actual file locations or a configured resource, rather
than treating equal version strings as one dependency. Compatibility edges do
not require equal versions: a PostgreSQL server, client package and Ruby driver
have different version schemes. A configured service, its project bindings and
host runtimes are separate existing entities, not new project-local duplicates.

## Opt-in and progressive delegation

Both routine and security tracks start off. Account rollout enables the
capability, not project scanning or service changes. Each project opts into
its requested inventory/upgrade scope; service mutation also needs its account
owner/admin's explicit consent. Enabling Paid's own target is equally explicit.

| Endpoint | Delegated behavior |
| --- | --- |
| Off | No recurring discovery or upgrade work for this scope. |
| Report | Discover versions, advisories, drift and missing coverage; no source/configuration mutation. |
| Prepare PR | Produce a tested, coordinated proposal; stop before automatic merge or service configuration writes. |
| Merge | Merge qualifying source changes; report operating adoption as pending. |
| Adopt | Also perform the authorized configuration change, rollout, health verification and recovery. |

Policies match ecosystem/package/service, update class and environment. A common
profile is routine=prepare PR, security=adopt. Patch/minor/major eligibility,
release age, maintenance window, maximum unavailability, budget and allowed
recovery actions are explicit policy inputs; a version label alone proves no
compatibility. Security can have its own priority, window and release-age rules.

The opt-in preview (see User and agent surfaces) shows the proposed settings
changes and effective coverage before enrollment. A security-auto profile must
explicitly obtain coding, merge and adoption rights; it must not silently
enable ordinary PR auto-merge. Propose `policy_scoped` as a
new narrow project merge mode; existing `off` continues to deny automatic merge.
Existing `all` never bypasses an upgrade plan's earlier stop. Phase policy,
repository protections, current-head reviews/checks and explicit human-only
holds still apply. An external requirement for a human review is an observable
constraint, not something the upgrade system can waive.

Revocation or a tighter policy prevents further unstarted mutations. A running
operation reaches a defined safe checkpoint and may perform only its previously
authorized containment/recovery; revocation never causes an unsafe forced kill.
Repository configuration may request grouping or validation, but cannot grant
authority, change trusted registries, opt in another consumer or enlarge a budget.

## Discovery, producers and compatibility groups

Run bounded scheduled discovery through existing job admission. Resolve public
release metadata with caching, pagination and source-specific rate limits;
deduplicate advisory aliases and unchanged observations. Do not clone/build on
every discovery poll or unrelated merge. Reuse immutable artifacts when their full dependency,
architecture and build-recipe identities match, without treating reuse as tests.
Unchanged dependency inputs reuse their preparation; changed application source
can still require a new application artifact. A prepared-cache miss uses a
qualified ordinary build path rather than becoming an independent acceptance gate.

Qualify the updater choice on identical disposable fixtures: Paid agents with
existing package tools, Dependabot Core and self-hosted Renovate. Record coverage,
repeatability, machine-readable evidence, isolation, execution cost, license
obligations and maintenance effort. Compare Updatecli for custom runtime/image
pins. Require no paid service or commercial license; no candidate is selected yet.
Use supported interfaces, retain Paid's pin registry for custom consistency groups,
and avoid human-log scraping or internal APIs. Select the smallest proven tool
set; this comparison does not require a generic pluggable updater framework.
Qualify vulnerability inputs separately from update generation. A producer's
inability to supply supported evidence is a visible coverage gap, not permission
to execute package scripts on Paid's host.

Select one producer per overlapping manifest scope: an existing Dependabot
installation, Renovate or a qualified Paid adapter. Onboarding must disclose
replacement/coexistence choices. Adopt a matching existing PR when authorized;
do not create competing PRs for the same upgrade. Configure a delegated producer
to respect Paid's selected endpoint, including no PR creation in report mode
and no independent merge when Paid owns merge/adoption coordination.
Report-only enrollment does not revoke an independently authorized existing
bot's actions. The opt-in preview discloses that distinction; coordinated
automation requires explicit producer handoff before claiming end-to-end
control.

Build explicit compatibility groups from manifests, Paid's pin registry,
configured constraints and service bindings. Examples include Rails component
gems, Ruby plus image/checksum/CI pins, PostgreSQL server/client/service defaults,
and application/server compatibility during a Temporal upgrade. Resolve fixed
Git refs and vendored forks against their recorded adoption/retirement condition;
never replace an upstream contract pin merely because a CLI release is newer.

A plan snapshots every required occurrence and consumer before writing. New
consumers, changed source, manual configuration edits, updated policy, changed
advisories or a different artifact digest invalidate affected approvals and
evidence. No source occurrence is silently skipped because it is outside the
registry: discovered unregistered locations are reported as drift.

Cross-repository groups use compatible intermediate states and ordered merges;
GitHub does not offer an atomic multi-repository merge. If no safe intermediate
state exists, require a qualified joint rollout path. Partial source integration
is visible, and Paid never force-pushes merged history to pretend it was atomic.

## Plan lifecycle and evidence

```mermaid
flowchart LR
  A[Observed] --> B[Planned]
  B --> C[Prepared and verified]
  C --> D[Source integrated]
  D --> E[Adoption pending]
  E --> F[Drain and adopt]
  F --> G[Observe and verify]
  G --> H[Complete]
  F --> I[Recovery]
  G --> I
```

These are milestones on a durable plan, not a requirement to manufacture a PR
for a configuration-only change. Such a plan records source integration as not
required and presents the exact service configuration diff for its selected
delegation. Review-only plans stop at their authorized endpoint. Every stage can
also be blocked, unavailable, cancelled or superseded with a specific reason.

Existing issue/run/PR delivery performs code changes and compatibility repairs
within the plan's bounded same-work authority. Temporal coordinates long waits
and retries; activities perform I/O and recheck authority. Reuse existing
budgets, central admission, technical blockers and ownership instead of adding
a second scheduler. New workflow hooks require the existing patch/replay rules.

Each mutating step uses an idempotency key and fenced resource lease, rechecks
the current plan/policy and records a receipt. Do not hold a database transaction
over builds, network calls, drain waits or Docker operations. Resume reconciles
actual state after a crash before repeating a side effect. A stale worker cannot
promote a superseded target. Automatic compatibility repairs retain finite
attempt/time/cost limits; exhaustion opens responsible technical work.

Required source evidence is bound to current heads and target artifacts. Required
operating evidence includes configuration revision, host/runtime IDs, resolved
platform digests, observed version/capability and application-level health.
Plan completion requires all in-scope targets, not only the first canary. A
source-merged but old runtime remains adoption-pending or failed, visibly.

## Service configuration and operating adoption

The existing `ServiceContainer` is account-owned; project bindings select it,
and host runtimes derive from its configured source. Adoption covers the source
declaration and every affected concrete runtime. Changing `image` alone cannot
complete the plan. Preserve configuration customizations and exact old/new
versions for recovery; do not overwrite unrelated environment or host settings.

For a project-configured shared service, require consent under the effective policy of every
affected project plus service-owner authority. An opted-out or unknown consumer
blocks shared mutation, including a security update. Where supported, move only
opted-in consumers to an independently isolated replacement and retain the old
resource for others; otherwise expose the owner decision and vulnerability.
Never infer consent from project association or an administrator's repo access.

Acquire a drain fence before counting active references. Provisioning, new
bindings and new claims must honor that fence so a zero count cannot race a
new consumer. Drain is bounded and does not cancel active runs. Target/resource
identity changes require a new preflight. When delayed, retain a restartable
plan and publish an actionable condition rather than silently waiting forever.
Every participating provisioner, claim/binding actor and cleanup/reconciliation
worker must advertise the supported
fence protocol before adoption is enabled. Legacy or unobservable actors block
that transition; merging fence-aware source alone does not prove the running
workers enforce it.

Upgrade resources carry plan identities and leases recognized by existing
janitors, reconcilers and capacity admission. Zero agent references does not
make a migration/canary resource orphaned. Lease expiry requires reconciliation
against the journal before cleanup; it does not authorize deleting data.
Replacements, verification copies and recovery storage consume admitted capacity.

Image allowlists remain enforced. Automatic selection can use an existing
allowlisted artifact or an owner-delegated policy that issues an exact,
service-scoped digest approval for this plan. Never add a broad wildcard, widen
another user's allowlist or bypass model validation. Registry, repository,
signer/provenance requirements and architecture are part of that delegation.

Classify each resource explicitly as disposable or durable; unknown is durable.
Paid's per-run test databases can be disposable, while its own PostgreSQL and
Redis may carry durable state. The image name alone does not decide that.
Before a durable transition, validate a service-specific migration and recovery
recipe against representative isolated data, prove backup restore, and record
accepted downtime and write-loss limits. Zero accepted write loss is the default.

After writes in a new data format, an old image plus the old volume is not a
rollback strategy. Recipes must account for write quiescence, replication or
safe forward recovery; snapshot restore may not discard acknowledged writes
unless that exact loss bound was explicitly delegated. Unsupported transitions
remain blocked, rather than stopping, deleting or recreating data blindly.

Stage replacements/canaries where supported, validate consumer compatibility,
switch only through a qualified endpoint, and observe before retiring the old
resource. Unhealthy targets trigger the recipe's bounded recovery. Retain
artifacts and recovery data until the declared retention/observation conditions
are met; capacity pressure cannot authorize destructive cleanup.

Paid self-adoption also needs an independently surviving executor and journal
when the plan changes Paid's DB, Temporal or workers. Do not entrust recovery
solely to the service being upgraded. Reuse qualified updater/executor machinery;
RDR-086's legacy-trigger bootstrap, task-safe drain and readiness identity remain
prerequisites, not assumed capabilities supplied by this proposal.

## Security update automation

A security candidate needs advisory identity, affected-version evidence, a
trusted provenance and a selected fixed target. Evaluate both declared packages
and actual installed artifacts/SBOMs. Distinguish affected, fixed, not affected,
unknown coverage and no fix available. Unknown or failed advisory lookup never
clears an exposure; incompatible/unrelated advisories never enlarge authority.

Under an explicitly enabled security=adopt policy, execute preparation,
compatibility repairs, validation, merge, configuration migration, rollout and
post-adoption security verification without a routine per-update approval.
The chosen update must actually remove the identified exposure. Prefer the
policy's least disruptive supported fix, with qualified major/runtime migrations
available when needed and authorized; do not permanently cap security automation
at patch versions. Missing migration/review capability remains visible technical
work, not an automatic human-only label on every security PR.

Urgent security work may bypass routine batching, release-age delay and
maintenance windows only where that exception was explicitly delegated. It
retains provenance, integrity, isolation, validation, data guarantees and central
capacity/budget controls. No available fix creates an exposed/no-fix finding;
only separately authorized mitigations may change operations in that case.

Security classification and permission come from verified plan/advisory records,
not branch names, PR text, labels or an agent's assertion. All external registry,
advisory and repository content is untrusted at its boundary. Restrict registry
hosts and credential scope, validate and bound responses, redact secrets, and
execute dependency scripts/compatibility tests only in isolated environments.
Semantic compatibility assessment uses agent_harness; an LLM result cannot grant
authority or replace executed verification.

## User and agent surfaces

Add an Upgrades view under Operations and a project Upgrades tab. Show inventory
coverage, declared versus observed versions, compatibility groups, normal and
security policy, active plans, source/adoption milestones, exposure, blockers
and recovery evidence. The opt-in preview lists affected services/projects,
available automation endpoints, proposed settings changes, effective coverage,
policy changes and unqualified capabilities.

Operators can preview, change policy, trigger discovery, approve a target plan,
pause/revoke, retry a qualified step and inspect receipts through the existing
authorized UI/API/agent-tool patterns. Agents get the same inspection/actions
under the same permissions. Project users cannot mutate shared account services
without service-owner authority. Routine technical waits remain in plan/work
diagnostics; concrete missing owner decisions appear in the Inbox. Retried
polls reuse findings/plans rather than flooding issues and PRs.

## Delivery and validation slices

The [issue tree](coordinated-upgrades-issue-tree.md) owns execution dependencies,
owner decision and qualification gates. These slices describe intended coverage;
they do not authorize implementation before RDR-087 reaches Final.

1. **Inventory and report:** both Paid and a managed project; qualify producer
   interfaces, opt-in, drift/advisory coverage and duplicate-producer handling.
2. **Coordinated PRs:** runtime/framework/image groups, source-ref retirement,
   exact-head verification and scoped merge delegation. No automatic adoption
   until its capability is qualified.
3. **End-to-end security:** automatic source-only, disposable-service and durable
   same-major PostgreSQL transitions with consumer fencing and recovery proof;
   demonstrate Paid's supported self-adoption path after its bootstrap proof.
   Full automatic-security support is not delivered until this slice passes.
4. **Broader qualified transitions:** service-specific major migrations and
   additional managers/backends, including Redis, Memcached, Elasticsearch,
   Temporal and Qdrant. Inventory remains honest about each missing capability.

An end-to-end claim always names its supported target classes. Slice 3 does not
advertise automatic Temporal or Elasticsearch adoption before their own
transition qualification; the product displays that capability gap explicitly.

Acceptance must exercise revocation, conflicting manual edits, overlapping plans,
untrusted sources, duplicate events, moving tags, missing platform images,
consumer opt-out, claim/drain races, failed backups, writes after migration,
worker restarts, control-plane outage and missing verification. Add isolated
replay/contract tests where existing workflow or producer contracts change.
No tests, live migrations or new capabilities are claimed by this design draft.
