# Paid Recommendation Decision Records (RDRs)

This directory contains Recommendation Decision Records for Paid's major architectural decisions.

## What are RDRs?

RDRs are specification prompts built through iterative research and refinement. Unlike Architecture Decision Records (ADRs), which document completed decisions, RDRs evolve during the planning phase as understanding deepens and viable options crystallize into a recommended approach.

The central objective is to capture both the final solution and supporting evidence to prevent purpose drift during implementation. For future records, the Paid-owned [authoring contract](future-authoring-contract.md) defines the status transitions, finalization record, LID handoff, and post-mortem trigger; it does not retrofit historical RDRs.

For more information, see the [RDR methodology](https://github.com/cwensel/rdr).

## RDR Status

The "Meaning" column states the future authoring contract's semantics for
RDRs created under it. Historical RDRs predate that contract and use these
same status labels without meeting its evidence bar (e.g. criterion-level
closeout for `Implemented`/`Partially Implemented`, or HLD/LLD/EARS linkage
for `Final`); see [the note above](#what-are-rdrs) — do not read a historical
RDR's status against this stricter meaning.

| Status | Meaning |
|--------|---------|
| Draft | Research or recommendation is mutable; it authorizes nothing. |
| Proposed | Reviewable recommendation awaiting an owner decision on its exact revision. |
| Accepted | Owner accepted the recommendation, but LID handoff is not yet implementation-eligible. |
| Final | Accepted, finalized, and linked to HLD/LLD/EARS; ordinary guarded delivery may begin. |
| Partially Implemented | Criterion closeout proves some criteria shipped and names every remaining owner/dependency. |
| Implemented | Criterion closeout proves every required criterion shipped; later post-mortem is separate. |
| Abandoned | RDR not implemented |
| Superseded | Replaced by another RDR |

## Rollout Guards

Any RDR that changes runtime behavior must include a `## Rollout Guard`
section before implementation begins. Use the smallest guard that lets an
incomplete RDR ship safely:

- **Feature flag**: name the `FeatureFlags` key, default state, enablement
  surface, rollback action, and cleanup criteria. Also state which
  implementation issue adds the key to `FeatureFlags::DEFINITIONS` and wires
  the runtime decision through `FeatureFlags.enabled?(:flag_name, project:)`.
- **Config gate**: name the tenant/project setting, default state, rollback
  action, cleanup criteria, and enablement surface.
- **Migration-only**: explain why runtime behavior is not exposed until a later
  RDR or issue.
- **Docs-only**: explain why there is no shipped runtime behavior.
- **None required**: justify why the change is safe to ship without a guard.

Issue implementations for an RDR must preserve the stated guard until the RDR's
closeout audit marks the guarded behavior complete and safe to make default.

An RDR draft, merged document, or filed implementation issue does not authorize
runtime work. Future implementation issues may be filed early, but must carry a
concrete RDR/LID prerequisite and explicit dependency. See the
[authoring contract](future-authoring-contract.md#authority-and-status-transitions).

## Implementation Issues and Closeout

RDR implementation issue trees should end with a closeout/validation issue. That
final issue validates the shipped code, tests, and docs against the RDR plan,
updates the RDR status, records any remaining gaps, and follows
[`closeout-checklist.md`](closeout-checklist.md).

Closeout issues are prerequisites to, not substitutes for, the umbrella's final
acceptance audit. Their PRs must use non-closing language such as
`Tracks #1234`; the umbrella's own final audit closes it with GitHub closing
language only when its evidence shows no required gaps remain. This avoids a
closeout PR bypassing the final audit or creating parent/child dependency
cycles.

## Declaring implementation ownership

Automated design-artifact reconciliation only treats an issue mention as the
*owner* of an RDR's implementation when the `## Metadata` section says so
explicitly. Use an `**Implementation prerequisite:**` (or `**Implementation
issue prerequisite:**`) bullet whose text names the owning issue immediately
after the phrase "tracked in" or "tracked by", for example:

> - **Implementation prerequisite:** Final RDR-NNN and reconciled `SEGMENT`
>   EARS claims. Implementation is tracked in [#1234](https://github.com/<owner>/<repo>/issues/1234).

An issue number appearing anywhere else in the document — related work, a
`Depends on`/`Blocked by` dependency, or incidental prose — is read as that
weaker relationship, never as the declared owner, and never alone authorizes
or completes implementation work.

## Index

### Proposed LID workflow

| RDR | Title | Status | Priority |
| --- | --- | --- | --- |
| [RDR-085](RDR-085-consolidated-lid-planning-approval.md) | Consolidated LID Planning Approval | Accepted | P2 |

### Foundation (Core Technology Stack)

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-001](RDR-001-web-framework-selection.md) | Web Framework Selection (Rails) | Implemented | High |
| [RDR-002](RDR-002-workflow-orchestration.md) | Workflow Orchestration (Temporal.io) | Implemented | High |
| [RDR-003](RDR-003-database-selection.md) | Database Selection (PostgreSQL) | Implemented | High |

### Security & Isolation

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-004](RDR-004-container-isolation.md) | Container Isolation Strategy | Implemented | High |
| [RDR-005](RDR-005-git-worktree-management.md) | Git Worktree Management | Superseded | High |
| [RDR-006](RDR-006-secrets-proxy.md) | Secrets Proxy Architecture | Implemented | High |
| [RDR-041](RDR-041-subscription-runner-auth-lifecycle.md) | Subscription Runner Managed Auth Lifecycle | Implemented | P1 |
| [RDR-055](RDR-055-agent-container-egress-allowlisting.md) | Agent Container Egress Allowlisting | Implemented | P1 |
| [RDR-058](RDR-058-execution-authority-network-and-isolation.md) | Execution Authority, Network Policy, and Isolation | Implemented | P1 |

### Agent System

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-007](RDR-007-agent-cli-abstraction.md) | Agent CLI Abstraction (agent-harness gem) | Implemented | High |
| [RDR-008](RDR-008-model-selection.md) | Model Selection Strategy | Implemented | Medium |
| [RDR-034](RDR-034-tier-based-runner-fallback.md) | Tier-Based Runner Fallback | Implemented | P1 |
| [RDR-059](RDR-059-immutable-agent-runtime-images.md) | Immutable Agent Runtime Images | Implemented | P1 |
| [RDR-072](RDR-072-api-conversation-delegation.md) | Delegate API Conversation Mechanics Through AgentHarness | Partially Implemented | P2 |

### Intelligence

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-009](RDR-009-prompt-evolution.md) | Prompt Evolution System | Implemented | High |
| [RDR-054](RDR-054-prompt-assembly-service.md) | Prompt Assembly Service | Implemented | P1 |

### Operations & Access

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-010](RDR-010-multi-tenancy-rbac.md) | Multi-Tenancy and RBAC | Implemented | Medium |
| [RDR-011](RDR-011-observability.md) | Observability Stack | Implemented | Medium |
| [RDR-039](RDR-039-exception-notification-custom-notifier.md) | Exception Reporting via `exception_notification` Custom Notifier | Implemented | P2 |
| [RDR-018a](RDR-018a-billing-aggregation.md) | Billing Aggregation System | Implemented | P2 |
| [RDR-024](RDR-024-multi-tenancy-isolation-strategy.md) | Multi-Tenancy Isolation Strategy | Implemented | High |
| [RDR-026](RDR-026-admin-interface-strategy.md) | Admin Interface Strategy | Implemented | Medium |
| [RDR-029](RDR-029-multi-tenancy-preparation.md) | Multi-Tenancy Preparation | Implemented | High |

### External Integration

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-012](RDR-012-github-integration.md) | GitHub Integration Strategy | Partially Implemented | High |
| [RDR-030](RDR-030-github-app-bot-account.md) | GitHub App Bot Account for Repository Actions | Partially Implemented | High |

### Service Infrastructure

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-020](RDR-020-service-container-architecture.md) | Service Container Architecture | Implemented | High |
| [RDR-073](RDR-073-marketplace-tool-sidecars.md) | Marketplace Tool Sidecars — Per-Run Hardened Tool Provisioning | Implemented (rollout guarded) | P1 |

### Interactive Chat

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-028](RDR-028-interactive-chat.md) | Interactive Chat for Agent-Driven Development | Implemented | High |
| [RDR-037](RDR-037-containerized-multi-repo-chat.md) | Containerized Multi-Repo Chat Sessions | Partially Implemented | High |
| [RDR-044](RDR-044-configuration-profiles-chat.md) | Chat-Driven Configuration Profiles (Operating Modes) | Implemented | High |
| [RDR-064](RDR-064-container-agent-chat-mode.md) | Container Agent Chat Mode | Proposed | P1 |
| [RDR-069](RDR-069-question-centered-chat-exploration.md) | Question-Centered Chat Exploration | Partially Implemented | P1 |

### Scaling & Distribution

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-019](RDR-019-remote-container-execution.md) | Remote Container Execution | Implemented | Medium |
| [RDR-033](RDR-033-worker-pool-scaling-algorithm.md) | Worker Pool Scaling Algorithm | Implemented | Medium |
| [RDR-043](RDR-043-zero-config-docker-capacity-autoscaling.md) | Zero-Config Docker Capacity Autoscaling | Implemented | Medium |
| [RDR-048](RDR-048-multi-host-docker-backend-support.md) | Multi-Host Docker Backend Support | Implemented | P1 |
| [RDR-057](RDR-057-remote-execution-data-contract.md) | Remote Execution Data Contract | Implemented | P1 |
| [RDR-060](RDR-060-external-execution-resource-ledger.md) | External Execution Resource Ledger | Partially Implemented | P1 |

### Quality & Automation

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-013](RDR-013-code-quality-backpressure.md) | Code Quality and Backpressure System | Superseded | High |
| [RDR-022](RDR-022-auto-merge-pr-strategy.md) | Auto-Merge PR Merge Strategy | Implemented | Medium |
| [RDR-023](RDR-023-automation-modularization-architecture.md) | Automation Modularization Architecture | Partially Implemented | High |
| [RDR-031](RDR-031-focused-agent-runs.md) | Focused Agent Runs — Single-Problem-Per-Run | Implemented | P1 |
| [RDR-032](RDR-032-eager-queue-seeding.md) | Eager Queue Seeding — Eliminate Auto-Pick Throttling | Implemented | P1 |
| [RDR-035](RDR-035-style-guide-evolution.md) | Style Guide Evolution | Implemented | High |
| [RDR-036](RDR-036-mutation-testing-for-ai-generated-tests.md) | Mutation Testing for AI-Generated Tests (Mutant) | Implemented | P1 |
| [RDR-045](RDR-045-live-web-app-preview-agent-verification.md) | Live Web App Preview and Interactive Agent Verification | Implemented | High |
| [RDR-046](RDR-046-polyglot-language-detection-and-test-execution.md) | Polyglot Language Detection and Test Execution | Partially Implemented | High |
| [RDR-047](RDR-047-work-category-queue-priority.md) | Work-Category-Aware Queue Priority — PR Continuation Over Fresh Issues | Implemented | P1 |
| [RDR-049](RDR-049-configuration-health-checks.md) | Configuration Health Checks | Implemented | P1 |
| [RDR-050](RDR-050-account-queue-fairness-mode.md) | Account-Level Queue Fairness Mode — Strict Priority vs. Cross-Project Fair Share | Implemented | P1 |
| [RDR-056](RDR-056-strict-test-driven-development-mode.md) | Test-Driven Development Modes with Human Test Review | Implemented | P1 |
| [RDR-063](RDR-063-operational-supervisor-delivery-health.md) | Operational Supervisor for Delivery Health | Final | P3 |
| [RDR-068](RDR-068-apple-platform-verification-workers.md) | Apple Platform Verification Workers | Partially Implemented | P1 |
| [RDR-074](RDR-074-project-readiness.md) | Settings-Aware Project Readiness | Implemented | P2 |
| [RDR-075](RDR-075-general-maintenance-runs.md) | General Maintenance Runs — Directed Audits and Recurring Repository Care | Final | — |
| [RDR-081](RDR-081-partial-closeout-lane-read-model.md) | Partial-Closeout Lane Read Model — Moving the Lane's Admission Off the Request Path | Accepted | P2 |
| [RDR-082](RDR-082-optional-outcome-feedback-for-autonomous-assessments.md) | Optional Outcome Feedback for Autonomous Assessments | Final | — |
| [RDR-086](RDR-086-deferred-operating-adoption.md) | Deferred Operating Adoption from Reviewed Source Integration | Proposed | P1 |

### Cloud Execution Readiness

RDR-057, RDR-058, RDR-059, and RDR-060 were drafted alongside RDR-061 as a
set of cloud-execution-readiness decisions and have all since been
implemented (see their entries under Security & Isolation, Agent System, and
Scaling & Distribution above).

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-061](RDR-061-infrastructure-safety-and-audit.md) | Infrastructure Safety Rails and Execution Audit Events | Implemented | P1 |

### Runner Intelligence

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-025a](RDR-025a-runner-quota-tracking.md) | Runner Quota Tracking and Quota-Aware Routing | Partially Implemented | Medium |
| [RDR-025](RDR-025-provider-quota-tracking.md) | Provider Quota Tracking and Quota-Aware Routing | Superseded | Medium |
| [RDR-038](RDR-038-free-models-catalog-and-runner.md) | Free Models Catalog and Runner | Implemented | P1 |
| [RDR-040](RDR-040-runner-model-compatibility-contracts.md) | Runner Model Compatibility Contracts | Implemented | P1 |
| [RDR-062](RDR-062-execution-network-policy-intent.md) | Provider-Neutral Execution Network Policy Intent | Implemented | P1 |
| [RDR-065](RDR-065-runner-model-selection-ux.md) | Runner Model Selection UX | Partially Implemented | P1 |

### Semantic Understanding

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-018](RDR-018-semantic-code-search.md) | Semantic Code Search (Qdrant + PostgreSQL full-text) | Implemented | Medium |
| [RDR-021](RDR-021-knowledge-base.md) | Knowledge Base Architecture | Implemented | High |
| [RDR-027](RDR-027-auto-enhance-knowledge-evolution.md) | Auto-Enhance and Knowledge Base Evolution | Partially Implemented | High |
| [RDR-042](RDR-042-change-intent-records.md) | Change Intent Records for the Knowledge Base | Partially Implemented | Medium |
| [RDR-052](RDR-052-codebase-aware-enhance-issue.md) | Codebase-Aware Issue Enhancement | Implemented | P1 |

### AI-Native Evolution (Phase 4)

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-014](RDR-014-learned-orchestration.md) | Learned Orchestration Strategies | Implemented | Medium |
| [RDR-015](RDR-015-end-to-end-optimization.md) | End-to-End Outcome Optimization | Implemented | Medium |
| [RDR-016](RDR-016-self-improving-coordination.md) | Self-Improving Agent Coordination | Implemented | Medium |
| [RDR-017](RDR-017-orchestration-scaling-laws.md) | Orchestration Scaling Laws | Implemented | Low |

### Linked-Intent Development (LID)

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-051](RDR-051-lid-aware-agent-runs.md) | LID-Aware Agent Runs and Brownfield Adoption | Implemented | P1 |

### Feature Creation

| RDR | Title | Status | Priority |
|-----|-------|--------|----------|
| [RDR-079](RDR-079-unified-tracker-work-items-linear-github-migration.md) | Unified Tracker Work Items with Linear Integration and GitHub Issue Migration | Draft | P1 |
| [RDR-053](RDR-053-new-feature-creation.md) | New Feature Creation — RDR-Driven Issue Trees with LID Support | Implemented | P1 |
| [RDR-066](RDR-066-feature-intent-approval-lifecycle.md) | Feature Intent and Approval Lifecycle | Partially Implemented | P1 |
| [RDR-067](RDR-067-approved-intent-conformance.md) | Approved Intent Conformance for Feature PRs | Partially Implemented | P1 |
| [RDR-070](RDR-070-facet-confidence-and-clarification.md) | Facet Confidence and Adaptive Clarification | Partially Implemented | P1 |
| [RDR-071](RDR-071-confidence-driven-issue-delivery.md) | Confidence-Driven Issue Delivery and Feature Completion | Partially Implemented | P1 |
| [RDR-076](RDR-076.md) | Layered Verification of Business Intent and Implementation | Partially Implemented | P1 |
| [RDR-077](RDR-077-automation-phases-and-work-item-authorization.md) | Automation Phases and Work-Item Authorization | Partially Implemented | P1 |
| [RDR-078](RDR-078-bounded-delivery-phase-authorization.md) | Bounded Delivery-Phase Authorization | Final | P2 |
| [RDR-080](RDR-080-project-delegation-after-settled-intent.md) | Project Delegation After Settled Intent | Partially Implemented | P1 |

The [2026-11-10 RDR-074–081 tracking reconciliation](audit-report-2026-11-10-rdr-074-081-tracking.md)
records current issue ownership, partial work, and pending acceptance boundaries.

RDR-069–071 form the [human-centered Inbox implementation tree](human-centered-inbox-implementation.md).
They extend chat and introduce an explicit confidence-driven feature policy;
RDR-066/067 continue to describe approval-gated features. The
[2026-10-22 final umbrella audit](audit-report-2026-10-22-human-centered-inbox-epic.md)
reconciles shipped diagrams, progress, assessments, scoped release, and
completion-forward-work behavior. It keeps #4309 open for bounded
investigations, held-issue publication, activation/isolation reporting, the
assessment corpus, and browser-backed diagram evidence.

The [2026-10-22 RDR-069 closeout refresh](audit-report-2026-10-22-rdr-069.md)
re-audits RDR-069 against shipped code and a live run (3043 examples, 0
failures; 23 `spec/system` examples skipped for a missing Chromium): RDR-069
stays **Partially Implemented**, now with only bounded investigations
(`QUESTION-EXPLORATION-010` and the investigation slice of `012`) outstanding.
That scope is claimed by two open issues: `#4317` (P08, labelled `planning`,
so auto-pick cannot reach it) and the focused `#4568` (no skip label), which
was filed on the premise that `#4317` was closed — that premise does not match
its current GitHub state. `#4322` depends on the outstanding scope explicitly.
That audit also closed a real divergence — human diagram comments were
persisted but read by nothing — by rendering them in the card, sharing one
comment payload across the HTML and JSON transports, supplying them to the
assistant's exploration context, and restoring a saved answer's recorded
evidence on reopen. #4322 stays open and keeps `Tracks #4309` language; only
the umbrella's own final acceptance audit may close #4309.

RDR-075, **General Maintenance Runs** (indexed above under Quality &
Automation), has an [explicit owner decision](https://github.com/viamin/paid/issues/4635#issuecomment-6901990906)
and a finalized HLD → LLD → EARS handoff. Its [2026-10-15 C75 audit](audit-report-2026-10-15-rdr-075.md)
recorded the earlier blocked state. The live tool-validation dependency
[#4604](https://github.com/viamin/paid/issues/4604) closed after merged
[PR #5060](https://github.com/viamin/paid/pull/5060) recorded the native-analyzer
and sidecar artifacts. Runtime work #4328–#4333
remains open. The `maintenance_runs` default-off tenant guard and the separate
RDR-073 tool guard remain authoritative.
[Umbrella #4326](https://github.com/viamin/paid/issues/4326) is open for its
final acceptance audit after the children and closeout resolve.

[RDR-076](RDR-076.md) is the consolidated **Partially Implemented** layered-verification
design. It covers correspondence between approved business intent and its
representations, flexible verification selection, durable intent records,
business validation and evidence coverage, and separate audit and repair
operations. Initial delivery is a bounded user-directed audit, evaluated with
and without formal models. The user accepted the design on 2026-10-14. The
intent/audit foundation has shipped; later phases and final acceptance remain
open under the issue tree below.

The canonical tracking umbrella is
[#4385](https://github.com/viamin/paid/issues/4385), with required replacement
work #4431–#4438 and optional integrations #4439–#4440. Their approved scopes
live in the accepted `docs/intent/layered-verification/` LLD/EARS — the 25
core claims for the required tree, and the optional PR-trigger and
scheduled-audit trigger contracts (`LAYERED-VERIFY-026`–`-032`) for the
optional pair, whose scheduled runtime awaits only RDR-075's scheduling
milestone ([#4332](https://github.com/viamin/paid/issues/4332)). Implementation does not depend
on closure of its own umbrella. The previous draft PRs and issue trees are
superseded by [consolidation PR #4430](https://github.com/viamin/paid/pull/4430).
Historical audit files retain their original names and numbering; they are
not the current implementation contract. See
[RDR-076's consolidation context](RDR-076.md#numbering-and-consolidation).

## Decision Summary

### Core Stack

- **Framework**: Rails 8+ with Hotwire for real-time UI
- **Database**: PostgreSQL with JSONB for flexible configuration
- **Workflows**: Temporal.io for durable, long-running operations
- **Background Jobs**: GoodJob for lightweight tasks, Temporal for complex workflows

### Security Model

- **Container Isolation**: Docker with hardened images, capability dropping
- **Secrets**: Proxy pattern—agents never see API keys
- **Git Isolation**: Worktrees for parallel agent work
- **Authorization**: Explicit membership tables + Pundit for RBAC

### Agent Execution

- **CLI Abstraction**: agent-harness gem with providers for Claude Code, Cursor, Gemini CLI, GitHub Copilot, Codex, OpenCode, Kilocode, Pi
- **Model Selection**: LLM-based meta-agent with rules fallback
- **Prompts**: Database-stored with A/B testing and automated evolution

### Operations

- **Observability**: Prometheus + Grafana stack
- **Multi-tenancy**: Account-based isolation from day one
- **GitHub**: PAT-based polling with graceful degradation

### Quality & Automation

- **Backpressure**: Immediate feedback loops for agent self-correction
- **Git Hooks**: Pre-commit/pre-push guardrails (RuboCop, Brakeman, etc.)
- **CI Pipeline**: Comprehensive quality and security checks
- **Project Configuration**: Auto-detect language and configure appropriate tools

### AI-Native Evolution

- **Learned Orchestration**: Orchestration strategies as data, evolved via A/B testing
- **End-to-End Optimization**: Bayesian optimization of full configuration bundles
- **Self-Improving Coordination**: Decomposition, retry, escalation policies evolve from outcomes
- **Scaling Laws**: Empirical discovery of orchestration scaling behaviors

## RDR Lifecycle

1. **Create**: Initial documentation of problem and constraints
2. **Research**: Investigation, findings integration, alternative exploration
3. **Finalize**: Lock before development; status becomes "Final"
4. **Implement**: Use as specification; no modifications during coding
5. **Close Out**: Use a final audit issue that depends on the implementation chain. That issue updates the RDR and README statuses to "Implemented" only after validating the shipped implementation against the RDR plan and acceptance criteria. If gaps are found, it creates specific dependent follow-up issues and leaves the RDR status unchanged or "Partially Implemented". Follow the [RDR Closeout Checklist](closeout-checklist.md) for the full, reusable process (including label hygiene so automation-pickable closeout issues are not accidentally blocked). Store the audit as an RDR-specific artifact such as `audit-report-2026-08-04-rdr-044.md` so multiple closeouts on the same date do not collide on one generic filename.
6. **Post-Mortem**: Add lessons learned after implementation, when useful.

**Critical Rule**: If implementation exposes fundamental flaws in an RDR, abandon the code, incorporate learnings back into the RDR, and restart.

## Creating New RDRs

Start from Paid's [future authoring contract](future-authoring-contract.md)
and its [template overlay](future-authoring-template.md) — they define the
status transitions, minimum decision/evidence content, rollout guards, and
LID handoff that apply to every new RDR. The upstream
[RDR repository template](https://github.com/cwensel/rdr/blob/main/TEMPLATE.md)
is the underlying structure the overlay adapts; use it only as background,
not as the starting document.

Before assigning a number, check both merged RDRs and open PRs that add or rename
`docs/rdrs/RDR-*.md` files. Use the next number after the highest reserved number across
`origin/main` and open PRs so parallel RDR work does not collide.

Key sections:

- **Problem Statement**: What challenge are we addressing?
- **Context**: Background and technical environment
- **Research Findings**: Evidence from investigation
- **Proposed Solution**: Technical design with rationale
- **Alternatives Considered**: Options explored and why rejected
- **Trade-offs**: Positive/negative consequences, risks
- **Rollout Guard**: Feature flag or config gate with enablement surface and
  wiring issue, migration-only/docs-only note, or explicit "none required"
  justification
- **Implementation Plan**: Prerequisites, steps, files to modify
- **Validation**: Testing approach and scenarios

## Related Documents

- [VISION.md](../VISION.md) - Project philosophy and principles
- [ARCHITECTURE.md](../ARCHITECTURE.md) - System architecture overview
- [ROADMAP.md](../ROADMAP.md) - Implementation phases
- [DATA_MODEL.md](../DATA_MODEL.md) - Database schema design
- [AGENT_SYSTEM.md](../AGENT_SYSTEM.md) - Agent execution details
- [PROMPT_EVOLUTION.md](../PROMPT_EVOLUTION.md) - Prompt management
- [SECURITY.md](../SECURITY.md) - Security architecture
- [OBSERVABILITY.md](../OBSERVABILITY.md) - Monitoring design
- [STYLE_GUIDE.md](../STYLE_GUIDE.md) - Development conventions
