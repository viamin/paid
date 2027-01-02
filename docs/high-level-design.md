---
parent: root
prefix: PAID
---

# High-Level Design: Paid (Platform for AI Development)

> This is the LID high-level design — the top of the arrow of intent. It states
> the *why* and the *how* at the project level. Per-component detail lives in
> `docs/intent/` as low-level designs (LLDs) and EARS specs, added as the
> project grows. For deeper narrative on any topic below, see the linked
> long-form docs under `docs/`.

## Autonomous factory operation

Paid can complete software-factory work without mandatory human input. Human
feedback and reference evaluations may improve outcomes but are optional;
their absence must not become a delivery or closeout prerequisite. Preserve
explicit owner-imposed holds until the owner withdraws them, and preserve
truthful evidence rather than manufacturing human validation.

## Problem

Shipping software with AI coding agents is no longer bottlenecked by code
generation. Frontier models write plausible code on demand. The hard problems
have moved elsewhere:

- **Trust.** An agent that writes code is also an agent that can exfiltrate
  secrets, mutate state, and merge its own work. Running it safely means
  isolating it, scoping its credentials, and enforcing the configured merge policy.
- **Repeatability.** Each agent session starts with no memory of the last one.
  Prompt, model, and workflow choices made in one session do not carry forward
  unless they are captured as data.
- **Observability.** You cannot improve what you cannot measure. Token cost,
  iteration counts, success rates, and prompt effectiveness are invisible in an
  ad-hoc agent run.
- **Coverage truth.** Safety automation is only trustworthy when its operator
  surfaces distinguish a completed check from an unavailable one. Polling
  failures, disabled checks, and stale evidence must remain visible rather
  than being represented as a healthy empty result. Agent-reported verification
  is distinct from commit-bound, recorder-owned execution evidence; neither an
  artifact nor a reported pass alone establishes arbitrary acceptance coverage.
- **Design traceability.** Repository design records, tracked delivery work,
  and Paid's local links must be reconciled from explicit evidence. A failed
  repository read is unknown coverage, never proof that no work exists.
  RDRs record proportionate decision evidence; the HLD → LLD → EARS arrow owns
  implementation design and observable behavior, so an accepted RDR alone is
  never runtime authority.
- **Orchestration.** Turning a labeled issue into a merged PR is a multi-step
  workflow — plan, execute in an isolated container, open a PR, respond to
  review — that must be durable, resumable, and parallelizable.
- **Work-item continuity.** Work tickets may originate in GitHub or an
  external tracker, but Paid needs one trustworthy workflow and assignment
  boundary for them. Pull requests remain review artifacts rather than being
  conflated with tickets.

Paid exists to make AI agents useful and safe for real software work by solving
these problems together, as one system.

## Approach: Data Over Configuration

Paid's load-bearing bet is that **configuration is ephemeral, but data
endures**. Every decision point that could be hardcoded as configuration is
instead stored as data — prompts, model preferences, workflow patterns, quality
thresholds. Prompts are versioned entities with lineage and metrics, not
hardcoded strings; model choice is logged, not pinned; quality thresholds are
queried records, not constants. Over time the system learns what actually works
rather than what was assumed to work. See `docs/VISION.md` for the full thesis.

This is the through-line for every component: when a behavior could be a rule or
a record, Paid stores the record.

Tracker work enters the platform through provider-neutral contracts that retain
both normalized orchestration fields and provider-native evidence. This lets
Paid extend beyond GitHub without erasing provider-specific lifecycle,
assignment, relation, or pull-request meaning. New unified tracker surfaces are
introduced behind default-off account-and-project-scoped rollout guards, while
existing GitHub automation remains stable during migration.

## Approach: Isolation by Default

Agents run in Docker containers built from a dedicated agent image
(`docker/agent/Dockerfile`). They receive scoped, short-lived credentials via a
secrets proxy rather than long-lived tokens; they operate in isolated
backend-selected workspaces (named-volume clones by default, legacy worktree
bind mounts only when explicitly requested); and they cannot interfere with
each other or reach the host.
Isolation is the precondition for running multiple agents in parallel and for
giving an agent broad permissions inside its container without broad
permissions on the system.

Specialized verification environments follow the same boundary. Apple project
code executes in disposable macOS guests, never on their host; guest egress is
resolved through the same Paid authority and network-policy path as agent
containers, with Paid-controlled DNS and proxy enforcement rather than guest
or repository-managed credentials.

Prepared dependency images extend the same isolation boundary to expensive
review setup. An owner may opt an individual review into a project-bound,
immutable dependency environment assembled separately from provider execution.
Reusing verified dependency artifacts reduces repeated setup without sharing a
writable bundle across runs. Image identity and a successful dependency check
establish environment capability; only executed tests establish test results.
The ordinary review, acceptance and merge gates retain their authority. The
[container runtime design](intent/container-runtime/container-runtime-design.md)
owns preparation, invalidation and selection; the review-goal design owns
truthful review outcomes when capability is unavailable.

## Proposed: Coordinated upgrades

A proposed opt-in upgrade capability would keep Paid itself and managed projects'
dependencies, language runtimes, build images and configured service containers
current through the same lifecycle. Routine and security updates would have
independent, progressively delegated policies. Full security automation would
cover verified runtime adoption as well as source integration, without waiving
repository protections, tenant isolation or data recovery requirements.

Source acceptance and operating adoption remain separate facts. Shared services
require authority for their complete consumer scope, and Paid cannot infer
operating success from a version edit or a merged PR. This proposal extends
merge and deployment delegation only after explicit owner acceptance; current
policies remain in force. See [RDR-087](rdrs/RDR-087-coordinated-dependency-and-service-upgrades.md)
and the [proposed upgrade design](intent/coordinated-upgrades/coordinated-upgrades-design.md).

## Approach: Human Final Say

Every code change goes through a pull request. By default a human merges each
one — human review is where quality is enforced, trust is built, and the system
learns from feedback. A project owner may opt a project into auto-merge
(`auto_merge_mode`: `off` by default, `dependabot_only`, or `all`), in which
case qualifying PRs merge without a per-PR owner click; that delegation is
explicit, scoped, and revocable. The Paid Review Bot (`paid-code-reviewer[bot]`)
adds an automated review pass, but the authority over whether a change lands
always rests with a human — exercised per-PR by default, or through the
auto-merge configuration when the owner has enabled it. An agent can retain
that human decision for a particular PR by applying the structured
`paid-hold-review` label; the hold blocks auto-merge and makes the PR an
actionable Inbox item until a human releases it.

An authorized project automation owner may explicitly approve and delegate
one design revision through the [auto-merge design](intent/auto-merge-strategy/auto-merge-strategy-design.md).
This one-time authority binds the repository, PR head, design issue and reviewed
criteria, including when project auto-merge is off. It preserves repository
protections and explicit holds; post-merge acceptance uses guarded closeout.
It grants no authority over implementation, deployment or unrelated issues.

Execution delegation is distinct from an attestation that a particular pull
request head was reviewed. Under the accepted design in
[RDR-078](rdrs/RDR-078-bounded-delivery-phase-authorization.md), a project may
offer an authorized user an explicit, auditable authorization for one identified
work item's `Automation::Phases` delivery phase and same-work repair lineage.
A delivery phase is not a project milestone. Such an authorization can let Paid
perform in-scope review and repair iterations, but it never makes a stale GitHub
approval current or waives repository review, CI, security, branch-protection,
or tenant policy. Its selected stop-before phase is enforceable even where
project defaults would otherwise proceed; merge is included only when separately
selected and repository-required fresh reviews still apply to the current head.
Without an explicitly selected bounded stop for that lineage, the project's
existing auto-merge policy remains the default: a fully automatic project may
merge a qualifying PR without another per-PR human decision. A bounded stop
is a deliberate exception, not a default checkpoint or a way to override an
independent human-only review hold.
Authorization does not extend through mentions, dependencies, child work,
milestones, releases, deployments, or settings changes. Scope expansion,
changed intent or policy, a newly discovered risk, and unknown correspondence
require a visible reassessment before further work. `automation_phases` remains
default-off until separately enabled after accepted implementation evidence.

The same human review boundary applies when a completed issue is reopened:
Paid parks the reopened issue for validation of the prior closure and current
intent before it can return to work or be completed again. See
`docs/intent/issue-reopen-review/`.

Paid's own reviewer follows the same human-final-say posture at the
comment-policy level: every preset on the project-level `review_depth`
control (`Focused`, `Balanced`, `Thorough`, default `Balanced`) enforces the
same evidence bar and the same "comments reserved exclusively for
actionable changes" rule. What the preset varies is **investigation depth**
— how far beyond the obvious correctness and security floor the reviewer
looks before deciding a comment is warranted — never the bar for posting
one. The effective preset is snapshotted onto each review run at creation
time so a later project change cannot retroactively alter an in-flight
review's behavior. See `docs/intent/review-depth-presets/`.

Human attention can also move earlier in the lifecycle. For approval-gated
features, the
`human_led_feature_factory` project operating mode ([RDR-066](rdrs/RDR-066-feature-intent-approval-lifecycle.md))
makes human approval of a feature's design the boundary before
implementation of that feature's work runs. Existing projects opt in; new
account onboarding proposes the mode as the default project posture with a
reviewable settings plan. The mode composes with — never replaces — the
project's independent auto-merge and TDD test-review choices.

An accepted, not yet Final, independent LID planning-approval policy would let
users review one complete, linked plan instead of approving each planning stage.
Coverage and
traceability would remain unchanged, and provisional decisions would not
become implementation authority before approval of the exact plan revision.
[RDR-085](rdrs/RDR-085-consolidated-lid-planning-approval.md) and the
[LID-aware run design](intent/lid-aware-agent-runs/lid-aware-agent-runs-design.md#proposed-planning-approval-policy)
record the planning contract; current policy remains in force pending Final
handoff and implementation. Repository-owner adoption must explicitly reconcile
mandatory planning stops through the versioned Paid-owned overlay; a project
setting alone cannot override repository instructions. Shared feature approval,
conformance and effective execution policy retain their respective authority.

Onboarding itself is planned to become chat-led: a fresh account picks a
provider API key first, lands in a working Low-tier chat with an auditable
concrete model choice, and is walked through the
rest of a minimal setup — an agent-run runner, a GitHub project and
credential, optional Linear, and an operating profile — adapting to what the
user reports using, with the existing step forms remaining as a fallback. See
`docs/intent/onboarding-chat-setup/`.

Each approval is retained as an immutable revision binding its authorized
human actor to exact design PR heads. Feature release is a distinct transition:
it fails closed until that latest snapshot remains current and every required
design artifact has merged, then records the merged repository baseline and an
audit event. See `docs/intent/feature-approval/`.

Selected Inbox detail views expose a read-only progress projection from these
authoritative records. It distinguishes design, strict-TDD test review, code
review, owner approval, and merge gates; binds decisions to current revisions;
and uses the same contract for web, scoped bearer-token API, in-app MCP tools,
and contextual chat. Queue listings
and badges remain cheap local projections and do not construct this detail
evidence. See `docs/intent/operator-inbox/`.

Navigation badges direct attention to work the signed-in operator can act on.
Each opens its counted collection, with an exact total and a way to address
the items. Operators can hide the badges across devices without changing work.
See [10 Badge Commandments](https://randsinrepose.com/archives/badge-commandments/).

For approval-gated features (RDR-066/RDR-067), the same authority applies at
the design level: an agent PR that drifts
from the human-approved design stops and asks a human. A one-PR exception can
never change approved product behavior, constraints, scope, or acceptance
criteria — product-level changes route through an amended RDR/LID design that
a human approves and merges before affected work resumes. See
`docs/intent/approved-intent-amendment/`,
`docs/intent/approved-intent-merge-guard/`, and, for the Inbox decision flow and
Mark approved action that records the initial approval, `docs/intent/feature-approval/`.
Before that merge boundary is enabled, `docs/intent/intent-conformance-rollout/`
defines a read-only shadow review, independently adjudicated representative PR
corpus, predeclared promotion thresholds, and operator rollback path.

The planned confidence-driven policy in
[RDR-069](rdrs/RDR-069-question-centered-chat-exploration.md),
[RDR-070](rdrs/RDR-070-facet-confidence-and-clarification.md), and
[RDR-071](rdrs/RDR-071-confidence-driven-issue-delivery.md) makes contextual
chat the exploration workspace reached from Inbox. Agents produce aids suited
to the question and the person; diagrams are temporary tools, while answers
and evidence endure. Durable preferences require explicit user statements.

Under this policy, each material facet has separate numerical intent certainty
and technical confidence. An issue becomes actionable when each required score
passes independently configured thresholds (80/100 each by default), its
dependencies permit work, and its relevant design documents are merged. No
additional whole-feature approval click is required. The agent judges evidence
and relevance; code enforces policy, revisions, access and thresholds.

New findings create follow-up issues blocking feature completion, or update
unstarted issues. They do not pause in-flight work, including when feature-flag
isolation is impossible. Flags contain unfinished behavior where feasible;
completion verifies acceptance and dependencies before declaring activation
readiness. Normal CI, security, quality and release controls remain applicable.
Feature policy snapshots keep existing approval-gated work unchanged until
deliberately migrated. These are planned capabilities, not claims of shipping.

After product intent is settled, a project can deliberately choose whether Paid
continues bounded downstream delivery or preserves today's conservative Inbox
posture. That setting composes with the existing approval, confidence, phase,
bounded-authorization, and repository controls through one effective-policy
contract; it cannot refresh review evidence or enlarge a work item's consent.
Current intent/evidence revisions are rechecked at every boundary, and a
material delta routes to a focused human decision. The accepted authority,
pilot metrics, and rollback posture are in
[RDR-080](rdrs/RDR-080-project-delegation-after-settled-intent.md).

For autonomous operation, [RDR-082](rdrs/RDR-082-optional-outcome-feedback-for-autonomous-assessments.md)
finalizes a future post-delivery evidence policy: optional, revision-bound
feedback can replace mandatory historical comparison only after its guarded
implementation ships. It preserves approval-gated conformance, optional
benchmarks, historical evidence, and ordinary authority controls. Feedback is
not execution authority, and unexamined default-good is not human approval or
a tuning signal.

An epic umbrella remains open until its authoritative child work and explicit
dependencies resolve, then receives a final acceptance audit against its
approved intent and evidence. The audit may correct bounded gaps or file
focused blocking follow-ups; only evidence-backed completion closes the
umbrella.

When a run ships only part of an issue, this accounting happens before its
successful closeout becomes terminal: every unmet criterion has a current
actionable owner or a clearly routed operator prerequisite. The parent retains
the PR evidence and explicit dependency edges; a merged audit alone is never
proof that its acceptance criteria passed.

Some acceptance criteria can be credibly checked only at a source PR head, a
merged revision, or an identified live environment. Paid records those as
stage-bound closeout verification work: a reviewed, versioned mapping binds a
recipe, one criterion, one target, and its resolved RDR-077 phase and
phase-scoped capability, and its bounded result remains unverified
until current evidence for that exact pairing exists. A merged-revision target
is GitHub's recorded merge, squash, or rebase revision for that source PR, or
an authoritatively verified descendant containing its reviewed head; an
ambiguous association is unknown. A merge never establishes deployment or
live-environment identity. The work stays in the existing Coding, Release &
Deployment, or Operations phase and capability recorded by its reviewed
mapping, reuses isolated technical validation and trusted live measurements,
and returns evidence to the existing criterion-level acceptance authority
rather than creating a deployment engine or an independent closure path.

A project may also host the layered-verification add-on: a bounded capability
that checks correspondence between approved business intent and its
representations (specs, formal models, tests, code) without treating a
passing check within one representation as proof of agreement across
representations. Its unit of work is a scoped business obligation, not a PR.
Audit and repair are deliberately separate operations with separate
authorization: an audit investigates, records evidence, and raises findings;
only a separately authorized repair can change canonical intent, models,
specs, tests, or code, and a completed audit or an approved clarification
never triggers one automatically. The add-on reuses Paid's existing execution,
knowledge, approval, and Inbox infrastructure rather than introducing a
parallel intent store or a new decision surface; a project's own LID, OKF, or
offered CIR records remain the canonical home for the obligations it checks.
See `docs/intent/layered-verification/`.

## Approach: All LLM Calls Through One Interface

Every LLM interaction in the application goes through the `agent_harness` gem —
never via raw HTTP to a provider API. This keeps provider-specific behavior
(error classification, rate-limit parsing, execution flags) in one place and
lets the control plane swap models and providers without scattered call sites.
The secrets proxy forwards authenticated requests from containers; it is
infrastructure, not an application-level LLM interface.

Application text requests use the same isolation boundary even when they are
not attached to a coding run. A disposable, text-only container has no
repository or Rails-workspace mount, receives only the selected runner's
scoped credential material, and is removed for every terminal outcome.

Interactive chat keeps execution authority explicit. API-mode inference may use
that disposable text boundary, while a separately selected workspace-agent mode
may execute a native CLI only inside the session's isolated workspace. A mode,
its credential/billing intent, privacy requirement, and tool-confirmation
semantics are persisted rather than inferred from a runner or silently changed
by fallback; an unavailable compatible route fails visibly.

## Tenets

The operating principles that tie the approaches above to day-to-day work:

- **Human understanding is the planning output.** Prefer explanations and
  experiments fitted to the person's question over preserving every artifact
  produced during exploration.
- **Certainty belongs to scope.** Prefer explicit uncertainty per facet over
  a single feature-wide judgment of readiness.
- **Learn through forward work.** Confidence-driven delivery favors follow-up
  tasks and completion accounting over interrupting useful execution. Applied to
  the whole factory, an obstacle is work to resolve: prefer correcting the cause
  and verifying the result over waiting, retrying unchanged work, or working
  around the problem; stop only the action that needs the missing condition,
  continue the independent work inside the delegated scope, and, when a wait is
  unavoidable, name the owner, the next action, and the evidence that lets work
  resume. Each role keeps its own authority: a coding agent repairs and
  verifies, a reviewer identifies the smallest repair and the check that will
  prove it, and a report-only agent identifies missing evidence and recommends
  how to obtain it.

- **Data over configuration.** When a behavior could be a rule or a record,
  store the record.
- **Provider independence.** Application LLM operations use explicitly
  configured runners and compatible models through `agent_harness`. No
  lifecycle step requires a particular vendor, and host credentials never
  silently override the selected runner's authentication or billing mode.
- **Human final say.** The authority over whether a change lands rests with a
  human — exercised per-PR by default, or through explicit, revocable
  auto-merge configuration that delegates the per-merge decision under rules
  the owner defined.
- **Isolation by default.** Agents run in containers with scoped credentials,
  in isolated workspaces, unable to reach one another or the host.
- **Observable everything.** Token cost, iteration counts, success rates, and
  prompt effectiveness are tracked as data so the system can learn.
- **No silent stops.** When automation stops acting on a work item, the system
  surfaces that it stopped, why it stopped, and what clears it. A blocked state
  legible only in the database is a defect, not a quiet success.
- **Bounded operational observation.** System-level delivery-health observation
  may analyze only sanitized operational facts and must remain advisory unless
  an independently reviewed, authorized, reversible action boundary exists.
  [RDR-063](rdrs/RDR-063-operational-supervisor-delivery-health.md) selects a
  default-off, project-gated shadow path; it authorizes no mitigation.
- **One LLM interface.** All application-level LLM calls flow through
  `agent_harness`; fail loudly rather than papering over provider differences
  in the control plane.
- **Models are commodities.** No bet on a single provider; today's best model
  is tomorrow's baseline.
- **Fix forward.** Never skip hooks, disable linters, or ignore failing tests.
  Fix the underlying issue. This is the check-level expression of the
  fixing-forward principle above: a failing check is work to resolve, not a
  reason to stop.

## Goals

1. **Turn labeled issues into merged PRs, end to end.** Watch, plan, execute in
   an isolated container, open a PR, and respond to review — as a durable,
   resumable workflow.
2. **Keep agents safe and isolated.** Scoped credentials, isolated container
   workspaces, and no path from an agent to a secret or to another agent's run.
3. **Make agent work observable and improvable.** Capture the data — tokens,
   cost, iterations, prompt lineage, quality — that turns guesswork into
   measurement.
   Recurring execution obstacles become reviewable, evidence-bounded proposals;
   they never authorize a repair or a new run merely by being detected.
4. **Stay portable across models and providers.** Swap the model or provider
   behind a component without rewriting call sites.
5. **Run in multiple deployment models.** Managed cloud and private deployment,
   with enterprise operations (SLO/SLA) and stable ecosystem extension points.

## Non-Goals

- **Not a replacement for developers.** Humans are the authority over changes;
  agents merge only on owner-configured auto-merge, which is off by default.
- **Not a prompt playground.** Paid manages production workflows, not
  experiments.
- **Not adversarial security review of downstream projects.** Paid runs agents
  the project's owner has authorized; securing the target codebase is that
  owner's responsibility.

## Target Users

Development teams who want to put AI coding agents to work on their GitHub
repositories with the safety, observability, and repeatability that ad-hoc
agent usage lacks — across managed-cloud and private-deployment models.

## Architecture

The system has four main layers. Full detail lives in `docs/ARCHITECTURE.md`
and `docs/AGENT_SYSTEM.md`; this section names the layers and how intent flows
between them.

1. **Rails control plane** — Hotwire UI, PostgreSQL, GoodJob background jobs,
   and the tenant/account model with row-level security. Thin controllers
   delegate to service objects (Servo, verb-noun naming). `db/schema.rb` is the
   canonical, self-documenting schema.
2. **Temporal orchestration** — durable workflows for agent execution.
3. **Container management** — Docker containers built from the agent image,
   using backend-selected isolated workspaces (named-volume clones by default,
   legacy bind mounts only for explicit compatibility paths); a secrets proxy
   supplies scoped credentials.
4. **Agent layer** — the `agent_harness` gem: a unified interface to CLI agents
   (Claude Code, Codex, Cursor, Gemini CLI, OpenCode, and others) and the
   single interface for all application-level LLM calls.

A phased unified work-item boundary extends the Rails control plane with a
provider-neutral ticket model. Phase 1 establishes its provider contracts and
default-off rollout guard; later phases add Linear as the first external
tracker, with one account connection, full supported synchronization, explicit
trust and identity mappings, assignment provenance and overrides, and an offline
idempotent migration of existing GitHub issues. Existing issue workflows run
through the unified ticket contract while pull requests remain separate
review artifacts linked to tickets. Subject to product confirmation, the
capability is proposed as default-off behind an account-and-project-scoped
rollout guard: project entry points evaluate their project context, while the
account ticket browser, Linear connection, and account trust defaults evaluate
the account tenant override without a project. This keeps every unified
surface guarded until synchronization, migration, conflict, and trust evidence
supports cutover. [RDR-079](rdrs/RDR-079-unified-tracker-work-items-linear-github-migration.md) and
`docs/intent/unified-work-items/` define the planned contract.

Apple verification workers extend the execution boundary without becoming agent
runners: the control plane sends source and provider-neutral manifests to a
disposable macOS guest, where a deterministic executor runs project build and
verification operations. The host lifecycle service never receives project
paths or commands; workflows become blocking only through digest-bound project
approval. Attempts queue behind operator-configured admission thresholds,
classify failures into a closed taxonomy that separates infrastructure results
from code defects, and enforce their approved lifecycle gates — required
verification stays pending until it runs or is waived, never silently skipped
and never fallen back to host execution. Structured results and screenshots
return through the artifact lane as private, retained project artifacts. See
`docs/intent/apple-verification-workers/` for the worker contract (profiles,
workflow revisions, attempts, waivers), `docs/intent/apple-guest-execution/`
for the immutable guest image catalog and guest protocol, and
`docs/intent/apple-verification-attempts/`,
`docs/intent/apple-verification-network-policy/`, and
`docs/intent/apple-verification-results/` for the attempt execution,
guest network, and results-and-artifacts contracts those attempts follow. The
lifecycle API is provider-neutral; its first implementation maps to Tart and
Softnet. See RDR-068.

A native client API layer extends the control plane for the iOS companion
app: a versioned `/api/v1` namespace of thin controllers over the same
services, Pundit policies, and tenant context the web UI uses, authenticated
by revocable personal access tokens (`Authorization: Bearer`) rather than
Devise browser sessions. The OpenAPI document (`docs/api/openapi.yaml`) is
the contract source of truth — request/response validation, provider
verification, fuzzing, and the independently developed iOS client all derive
from that one schema. Native surfaces are inbox and chat only; everything
else stays web-only, and refresh is polling with `ETag`/`304` support rather
than push. See `docs/intent/mobile-api/`.

A planned general maintenance capability extends manual and recurring
repository investigations — focused, issue-less questions and durable,
evidence-backed reports — without requiring a feature issue or PR first.
It consumes the marketplace tool-attachment and sidecar lifecycle rather than
building a second provisioning path, and keeps investigation separate from
any repair: a scan never mutates source code or opens a PR on its own.
Its intent-traceability recipe consumes shared design-artifact reconciliation
evidence to investigate RDR-to-issue coverage, duplicate work, and repository
ownership. Structural link and coverage states remain deterministic; only
semantic scope and ownership questions go through `agent_harness`.
A planned optimization recipe family extends that capability with
non-functional audits selected from a code-defined catalog and scoped by a
free-form natural-language target as readily as paths or symbols. Semantic
repair eligibility belongs to an `agent_harness` assessment; authorization,
budgets, idempotency, and revalidation remain deterministic code gates.
Automatic repair has an accepted, per-run, off-by-default policy, bounded to the
approved finding and unavailable to security hardening. See
`docs/intent/optimization-recipes/`; #4636 records the explicit owner
acceptance. This scoped policy decision does not itself enable implementation
or rollout; the base maintenance contract and its own guards still govern.
The [RDR-075 owner decision](https://github.com/viamin/paid/issues/4635#issuecomment-6901990906)
accepts the maintenance direction and its HLD → LLD → EARS handoff. See
`docs/intent/maintenance-runs/` for the implementation contract; runtime
admission remains default-off and issue-gated.

Intent flows from the control plane (an issue is picked, a prompt is built, a
strategy is chosen) into orchestration (a durable workflow), into container
management (an isolated environment is provisioned), into the agent layer (the
agent executes against its isolated workspace and opens a PR), and back to the
control plane
(metrics, review, the human merge decision).

Enabled capabilities declare their repository prerequisites through the
project-readiness arrow. Checkout-backed gaps are surfaced for authorized
operators and repaired only through an explicitly admitted bootstrap and
target-branch re-evaluation. Runtime verification and infrastructure health
remain bounded observations: they inform recovery without becoming a durable
"ready" latch or silently weakening required checks.

### Directory layout

```
app/
├── controllers/      # Thin controllers delegating to services
├── models/           # ActiveRecord: associations, validations, scopes
├── services/         # Business logic via Servo (organized by capability)
├── jobs/             # GoodJob jobs
└── views/            # ERB templates
docker/agent/         # The agent container image
docs/                 # Long-form docs; docs/intent/ holds the LID arrow
```

## Key Design Decisions

| Decision | Chosen | Rationale |
|---|---|---|
| Schema format | `schema.rb` + the `fx` gem | Self-documenting canonical schema; functions/triggers versioned in `db/functions/` and `db/triggers/`. |
| Tenant isolation | PostgreSQL row-level security on core tables | Enforced tenant scoping at the database, not just the application. |
| Change tracking | Logidze on configuration/access/financial tables | "Who changed what and when" where it matters; not on high-volume operational tables. |
| LLM interface | `agent_harness` for all calls | One place for provider behavior; swap models without scattered call sites. |
| Agent execution | Docker + isolated workspaces + secrets proxy | Isolation and scoped credentials by default. |
| Agent image tooling | Versions pinned from `agent_harness` contracts | Control plane and agent image stay in lockstep without separate pins. |
| Release management | release-please + Conventional Commits | Semantic releases from conventional commit headers. |

## Contributor verification

CI executes the complete non-system spec suite across isolated jobs while
retaining a stable aggregate test check and the whole-suite coverage floor.
Performance improvements must preserve behavior, tenant isolation and mandatory
checks. See `docs/intent/test-suite-performance/` for partitioning, coverage
aggregation and measurement intent.

Test impact analysis starts as a shadow measurement within contributor CI. The
existing full test runs and 80% whole-suite coverage gate remain authoritative.
A reviewed, immutable Crystalball fork revision records dependencies through the
normal RSpec runner, including shared setup. Only complete, fully verified main
runs may supply trusted maps. Predictions bind the cumulative committed change
from the last verified green main revision to the exact candidate, with explicit
fallbacks when evidence is unavailable or cannot cover a changed input.

Shadow results report predicted selections, fallback reasons, missed regressions
and total elapsed cost, including collection and artifact handling. Enabling
selective PR execution requires a separate measured rollout decision and an
accepted main-verification recovery path. Draft/ready CI policy and normal merge
authority continue to apply. The
[test-suite performance design](intent/test-suite-performance/test-suite-performance-design.md)
owns contributor execution and these measurements.

## LID adoption posture

This repository adopts LID in **Full** mode on a **going-forward** basis. The
HLD is the universal floor. LLDs and EARS specs are added as new features are
built and as existing subsystems are mapped over time; not all existing code is
traced yet, which is expected for brownfield adoption. When you build or change
a component, add (or update) its segment under `docs/intent/`.

The canonical agent instruction entry point is a concise navigation map, not a
second handbook. It makes universal boundaries visible and routes detailed
procedures to their owning design and operational documents; see
`docs/intent/agent-instruction-navigation/`.

## References

- `docs/ARCHITECTURE.md` — system design and technology stack
- `docs/AGENT_SYSTEM.md` — Temporal workflows and container management
- `docs/VISION.md` — the "data over configuration" thesis and guiding principles
- `docs/GLOSSARY.md` — domain terms
- `db/schema.rb` — canonical database schema with table and column comments
- `docs/rdrs/` — architectural decision records
- `CLAUDE.md` (canonical; `AGENTS.md` is a symlink) — operating workflow for agents

## Central execution admission

[RDR-084](rdrs/RDR-084-central-execution-admission.md) records the Final decision for one admission
boundary for Paid-owned executions, including agents, image builds,
interactive work, acceptance environments and maintenance. Its
[LLD](intent/execution-admission/execution-admission-design.md) separates
control-plane safety, protected interactive capacity and background work;
[EARS](intent/execution-admission/execution-admission-specs.md) and the
[producer inventory](intent/execution-admission/producer-inventory.md) retain
explicit unimplemented coverage. The Final handoff permits ordinary delivery;
it does not establish runtime implementation or change feature authority.
