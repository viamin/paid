---
parent: PAID
prefix: LID-RUNS
---

# Low-Level Design: LID-Aware Agent Runs

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment covers how agent runs recognize Linked-Intent Development projects,
> inject arrow-walking guidance, support `lid_planning`, and report coherence
> results back through pull requests.

## Purpose

RDR-051 reconciles Paid's autonomous run model with repositories that expect
Linked-Intent Development discipline. The repo already ships the core mechanics
for that reconciliation:

- project-level LID detection and storage
- prompt injection for LID repositories
- the `lid_planning` goal and optional `plan_doc_source`
- coherence-check execution for `create_pr`, `review`, and `lid_planning`
- Planning PR body generation and PR-description reporting for LID work

This segment records the shipped surface that the 2026-08-23 RDR-051 closeout
audited as fully implemented.

## Shipped Behavior

For repositories with `project.lid_mode`, prompt building appends a LID-aware
workflow section that tells the agent to read the HLD/LLDs/EARS, work
tests-first, add `@spec` annotations, run the coherence checker, and
materialize any confirmed elicited intent from enhancement into draft or
updated LLD/EARS artifacts before or alongside code changes.

Paid also ships a dedicated `lid_planning` run path. Users can queue a
docs-only planning run, optionally weight it toward a named plan doc via
`plan_doc_source`, and have PR creation generate a Planning PR body that keeps
the inferred-decision checklist visible for human review. The run path now
carries two explicit contracts:

- **Authored-intent weighting (LID-RUNS-005).** Named plan docs are authored
  intent, not a free-form hint. The prompt instructs the agent that decisions
  sourced from named plan docs map into HLD/LLD/EARS as authored rationale and
  MUST NOT carry an `[inferred]` marker; only code-sourced rationale is
  `[inferred]`. Queued-run prompt preparation includes both `plan_doc_source`
  and named docs in run metadata.
- **Output artifact contract (LID-RUNS-007).** A successful run must produce the
  required docs-only artifact set, validated run-kind aware: adoption runs (no
  `lid_mode`) require the HLD, at least one LLD and its EARS specs, the `## LID`
  block, and `docs/arrows/index.yaml`; refinement runs (`lid_mode` present)
  require at least one LLD and its EARS specs. The contract is server-side
  enforced at PR creation alongside the docs-only allowlist. Planning prompts
  enumerate allowed paths and require adoption configuration in root `AGENTS.md`
  or `CLAUDE.md` with an exact `## LID` heading and Mode/Version bullets, matching
  repository LID detection.

Finally, coherence checking is operational and intentionally soft-blocking:
failed reports are persisted on the run and surfaced in the PR body rather
than silently discarded.

### Coherence discovery scope (LID-RUNS-014)

Coherence discovery belongs to the current checkout. Code annotations, intent
definitions and drift candidates share the existing filesystem traversal, which
omits nested checkouts identified by a `.git` file or directory. Annotation
discovery retains its generated-directory exclusions; intent definitions and
drift discovery retain their existing scopes. The current root's own Git
metadata does not exclude its source.
Eligible tracked, untracked and ignored local source remains visible; other
revisions cannot satisfy or introduce references in the current report. Binary
files and source symlinks remain outside annotation discovery. Standalone use
does not require a Git repository or change the report's soft-blocking status.

### Spec-ID allocation collision detection (LID-RUNS-015..018)

Independently developed branches can allocate the same EARS ID for different
new claims. When one branch merges and a sibling later integrates, the
duplicates land without a Git conflict (the declarations are separate
additions in separate hunks), leaving duplicate declarations and ambiguous
Code/Test arrows that only surface during review (#5383: PR5370 vs merged
PR5294 on `SUBSCRIPTION-RUNNER-AUTH-008`; PR5283 vs main on
`CONTAINER-RUNTIME-054`; #5322 vs merged #5291 on `FOCUSED-RUN-011`).

The coherence check includes a structural branch-vs-target analysis, reported
in the same soft-block channel as the existing sections:

- **Inputs.** `Lid::CoherenceCheck` exports the run's recorded integration
  base (`agent_run.base_commit_sha`) as `LID_BASE_SHA` and the merge target
  (`project.default_branch`) as `LID_TARGET_BRANCH` into the container
  command. `bin/coherence-check.mjs` resolves the target ref from that env
  (or auto-detects `origin/HEAD` / `origin/main` / `origin/master` when run
  standalone), refreshes the target tip with a bounded `--depth 1` fetch
  (best-effort; local ref on failure), and uses `git merge-base <target> HEAD`
  so later integrations count even after the target advances. When shallow
  history hides the common ancestor, a readable `LID_BASE_SHA` provides a
  fallback. When neither resolves, the section is skipped with an advisory note — no
  findings, no failure. For an upstream-mode project the real merge target
  is the upstream repository's default branch, which the container's
  `origin` remote (always the fork — `Containers::GitOperations#clone_repo`)
  can never reach; `Lid::CoherenceCheck` recognizes that case
  (`project.upstream_pr_target?`) and exports `LID_TARGET_UNREACHABLE`
  instead of a branch name, so the script skips with an advisory note
  rather than silently comparing against the fork's own tree.
- **Collision rule (structural).** A collision is an ID whose declaration is
  new on both sides since the base — present in the working tree (the
  proposed head, uncommitted work included) and newly declared on the target
  tip, absent from the base tree. IDs declared at the base are excluded:
  an amended or unchanged shared claim is legitimate (LID workflow Phase 3:
  "Spec IDs are stable. Revisions mutate text, not IDs"). Two ancestry
  refinements keep reconciled states clean: when the target tip is already an
  ancestor of HEAD (the branch merged the target), independent-allocation
  detection is skipped in favor of tree-level duplicate scanning; and a head
  declaration whose complete claim is byte-identical to the target's claim
  for the same ID is treated as adopted. Heading claims include the section
  through the next peer or higher heading. List and bold claims include
  continuation lines through the next declaration, heading or peer list item.
  Table claims use the declaration row.
  No keyword or semantic content judgments are used.
- **Duplicate declarations in the proposed integration tree.** The check
  simulates the textual integration with `git merge-tree --write-tree` using
  the same resolved integration base
  (building a snapshot commit from the working tree through a temporary
  index, so uncommitted and ignored local source are included and the real
  index is never touched) and reports an ID whenever some (file, declaration-text) site
  occurs more often in the merged tree than it did at the base — including
  an exact copy of an existing declaration, which a presence-only check
  against the base would miss. This is what catches the
  auto-merge-without-conflict case. When `merge-tree` is unavailable, the
  check falls back to scanning the working tree and notes the limitation.
- **Evidence.** Findings cite the colliding ID, the head and target
  declaration sites (file:line plus the declaration text), the head's
  `@spec` Code/Test annotation sites (so the incoming claim and its
  annotations are renumbered together), and the base/head/target revisions.
  The parser persists the evidence as `collision_details`/`duplicate_details`,
  the `Target: … | Base: … | Head: …` revision line as
  `collision_revision_line`, and any advisory `Note:` lines (e.g. detection
  skipped because the target tip is already merged into HEAD) as
  `collision_notes`, alongside the existing counts; the PR soft-block
  section renders all of them together so evidence is never shown without
  the revisions it was compared against, and a skipped sub-check is never
  mistaken for a verified-clean result.
- **Advisory posture unchanged.** Collision counts join the existing
  coherence counts in the same failed/soft-block report; they do not create a
  new merge blocker, and unrelated advisory findings stay advisory exactly as
  before. The intent-rec conformance merge guard is a separate mechanism and
  is not extended here.
  This reporting work does not advance the proposed planning-approval policy:
  in particular, `LID-RUNS-011` remains an unchecked requirement for approving
  a materially changed plan revision before implementation continues.

External-agent entry points now expose the same contract explicitly instead of
assuming callers will infer it from run metadata:

- the authenticated project-interop API exposes the effective LID mode,
  detection metadata, and the rendered LID workflow contract for the project
- the read-only MCP `get_project` tool returns the same LID contract so remote
  agents using Paid's MCP surface can discover it without out-of-band docs
- `lid_planning` is explicitly supported for external orchestration through the
  existing run-trigger surface, including named plan docs
- Planning-PR correction support is advertised to external agents through the
  same LID contract once the dedicated review-goal correction loop shipped

## Closeout Status

RDR-051 is implemented. The follow-up gaps that previously kept this segment in
partial status are now shipped:

- the review-goal correction loop for Planning PR feedback (`LID-RUNS-004`)
- the elicited-intent materialization path in LID-enabled implementation prompts
- the external-agent LID contract through the interop API and MCP surfaces

Incremental brownfield `@spec` tagging remains the intended operating posture,
not a closeout blocker.

## What this is not

- **Not LID detection itself.** Repository detection remains covered by the
  `lid-detection` segment.
- **Not a guarantee that every historical file is already tagged.** Brownfield
  `@spec` linkage still matures incrementally as runs touch each area.
- **Not a hard gate that blocks PR creation on coherence drift.** The current
  product contract is a surfaced soft-block.

## Proposed planning approval policy

[RDR-085](../../rdrs/RDR-085-consolidated-lid-planning-approval.md) accepts
an independent project approval setting. This section is planning intent pending Final,
tracked by [#6158](https://github.com/viamin/paid/issues/6158); shipped behavior
above is unchanged until Final handoff and implementation.

Coverage remains `full`, `scoped` or disabled. UI labels distinguish LID coverage
(Entire repository / Selected paths) from Planning approvals (At each stage /
Consolidated final approval). Missing approval configuration preserves stage
approvals. Do not reinterpret or migrate existing coverage values.

Prompt assembly and the shared external-agent contract expose the same effective
policy and its repository-instruction precedence. Consolidated planning can draft
linked artifacts, edge audits, proposed decisions and verification strategy.
Blocking unknowns still require clarification. Preserve authored/inferred source
provenance separately from proposed/approved decision status.

The final approval package binds artifact revision and scope to its decision
summary and links. Reuse existing intent-approval and conformance capabilities;
server-side authority and revision checks must enforce the boundary. Prompt text
alone is insufficient. Rejection returns to planning; stale or duplicate responses
cannot resume implementation. Material intent changes require a newly reviewed
revision while preserving prior history. Semantic classification belongs to
`agent_harness`; deterministic code owns identity, authority and state validation.

### Repository instruction precedence and proposed overlay

The Paid-owned overlay contract is `paid-lid-planning-approval/v1`, specified
here, outside the vendored procedure. It is not activated by this document or
by RDR acceptance. #6158 must implement its negotiation and enforcement before
it is advertised as available. Repository owners opt in through an explicit,
reviewed declaration in their canonical instruction file naming that version,
the applicable repository/path scope, and consolidation of planning phases
1–4 only. This declaration must explicitly reconcile the mandatory stops in
`docs/lid/workflow.md`; merely selecting a Paid setting does not do so.

The proposed declaration has these required fields in a single
`## Paid LID planning approval` section: `Contract` (exactly
`paid-lid-planning-approval/v1`), `Scope` (explicit repository-relative paths or
coverage globs), `Consolidated stops` (exactly planning phases 1–4), and
`Adoption evidence` (the owner-authorized repository revision/decision). The
supporting implementation validates this structure and trusted adoption evidence;
a self-asserted agent comment is insufficient. Unsupported fields that change
scope or stop meaning require reconciliation rather than permissive parsing.
Project configuration also requires ordinary settings authority and explicit
selection; repository adoption alone does not switch the setting. Do not copy
this proposed declaration into Paid's canonical instructions in this task.

Agent system/developer constraints and explicit authorized task instructions
retain their instruction hierarchy. Within the repository contract, read the
canonical root instructions and all applicable path instructions at the pinned
revision. Resolve referenced instructions, including the vendored procedure.
An explicit owner-authorized overlay declaration may consolidate the named
planning stops only within its scope; other mandatory stops remain binding.
A conflicting, unreadable, unsupported-version or ambiguous declaration makes
consolidation unavailable and surfaces the reason with stage approvals still
required. More restrictive applicable path instructions cannot be silently
ignored. A plan must identify every affected path before claiming coverage.
Disabled LID remains disabled, not implicit authority to implement a proposal.

Snapshot the repository revision, instruction/overlay identities, configured
and effective approval modes, coverage, actor authority and reason for fallback.
Use this same projection in native prompts and `Interop::ExternalAgentLidContract`.
Expose it through existing UI/API/MCP authorization; agent-emitted text cannot
prove owner adoption. Vendored files and their provenance remain unchanged.
Phase 5 test review, explicit human-only holds and all execution controls retain
their independent authority. This task authorizes drafting the planning handoff,
not selecting this overlay for Paid itself.

### Lifecycle owner and immutable package identity

The LID-aware-run segment owns planning package assembly and correspondence.
The feature-approval segment owns feature decision authorization, immutable
approval history and release; approved-intent amendment/conformance owns product
scope drift. Extend those capabilities instead of creating parallel approvers
or a second feature approval record. `Automation::EffectivePolicy` owns execution
phase composition; its callers still enforce budgets, trust and other guards.

A package identity comprises tenant/account, project and repository identity,
work item and planning lineage, explicit scope/path set, manifest of artifact
paths and blob identities at immutable source commits, required design-PR head
map, decision-summary and verification-strategy identities, authored-source
revisions, and approval-policy/overlay revision. A monotonic lifecycle generation
identifies the presentation even if identical content is later resubmitted.
Links resolve to pinned content, not moving branches. The summary and underlying
artifacts must be presented together; missing source coverage prevents readiness.
Keep authored/inferred provenance independent from proposed/approved status.

For approval-gated feature work, use the existing `FeatureIntent` and
`FeatureIntentApprovalRevision`, `FeatureIntentPolicy`, readiness, `MarkApproved`
and `Release` contracts. For standalone planning, extend the shared capability
with an explicitly scoped planning subject; do not silently create a feature,
change `delivery_policy`, or enroll confidence-driven work in whole-feature
approval. The planning approval is an additional prerequisite where selected;
it never substitutes for that work's existing readiness policy. Physical storage
and migrations belong to #6158, after Final.

| State/event | Required result |
| --- | --- |
| Drafting; blocking question | Retain proposed artifacts and question; no ready approval package or dependent implementation. |
| Complete package presented | Freeze identity and generation; enter pending decision. |
| Authorized approve of current pending generation | Record actor, source, timestamp, identity and immutable decision once; proceed only to ordinary admission/release checks. |
| Reject/request changes | Record response; return same lineage to drafting, invalidate presentation generation; no cancellation or issue closure. |
| Duplicate command | Return recorded result for the identical actor/action/identity/idempotency key; do not enqueue twice. |
| Competing approve/reject or late response | One locked/conditional transition wins; loser receives a stale-state result without changing history. |
| Source, scope, summary or policy drift | Stop dependent continuation, preserve history and assess a new identity; old callbacks cannot approve it. |
| Material change | Present replacement package for authorized approval. |
| Unknown assessment | Remain in reassessment with a visible recovery reason; do not infer editorial equivalence. |
| Editorial-only correspondence | Retain evidence connecting old and new artifacts; no automatic new planning decision solely for formatting, but independently required exact-head feature approval/release still applies. |

### Materiality, concurrency and recovery

Use `agent_harness` to assess semantic materiality with pinned old/new artifacts,
source provenance and scope. The structured result is `material`, `editorial`,
or `unknown` with evidence references. Unavailable, malformed, incomplete or
stale output is unknown. Deterministic code compares identities and enforces
state; it never infers materiality from filenames, diff size or keywords.
An editorial result cannot refresh RDR acceptance, relax feature-head equality,
resolve an open product decision or enlarge scope.

Assess remote sources outside locks. At decision commit, lock the shared subject
or compare expected generation, then recheck actor authority, readiness, package
identity, required heads and effective policy against current facts. Persist the
decision and uniquely keyed continuation intent atomically; delivery retries
consume that same intent. Recheck at queue, dequeue, retry and the next externally
visible action. The prototype models serialized outcomes, not database isolation;
Issue #6158 must test approve/reject, drift/approve and rollback/dequeue races against
the database. Current `MarkApproved` reads readiness/heads before its model lock;
reuse does not imply these stronger checks already exist.

Timeouts, rate limits and transient source failures use bounded framework retries
with the original identity/idempotency key and current authority revalidation.
Permission failure, rejection, unsupported policy and stale generations do not
retry into approval. Exhaustion retains an explicit technical recovery condition.
No infrastructure retry fabricates a decision or discards prior evidence.

Policy is snapshotted at planning start. Changing stage to consolidated applies
to new planning only, unless the authorized user explicitly migrates the pending
lineage and a new package/generation is presented. Rollback to stage or revocation
blocks the next dependent boundary and retains pending/history records; it never
approves or automatically releases work. Running work is not force-killed, but
cannot pass its next controlled boundary on obsolete policy. Re-enabling a mode
does not revive callbacks from an earlier policy generation.

### Shared capability handoff

| Existing owner | Reuse and remaining integration |
| --- | --- |
| `FeatureIntents::ApprovalReadiness`, `FeatureIntentPolicy`, `MarkApproved` | Readiness and project-member authorization; add expected package/generation recheck atomically, not a second approval endpoint. |
| `FeatureIntentApprovalRevision`, `FeatureIntents::Release` | Immutable actor/head history and merged-design release; retain exact-head requirement even for editorial successors. |
| `IntentConformance::RecordDecision`, `VerifyAtMerge` | Head-bound conformance and amendment routing; planning approval cannot grant a product-scope exception. |
| `Automation::EffectivePolicy` and bounded authorization admission | Compose phase/delegation and explicit stop checks, then all caller-owned safety gates; planning does not create a grant. |
| `Interop::ExternalAgentLidContract`, Inbox feature decision projection | Add the same effective-mode, readiness, identity, generation, reason and decision result to native/API/MCP surfaces; all writes use shared authorization. |

Existing services are inspected foundations, not proof of consolidated-policy
support. The retained [planning experiment](../../experiments/lid-planning-approval/README.md)
records the bounded walkthroughs, model limits and remaining Final conditions.

Plan approval does not expand execution authority or alter test-first, coherence,
merge, budget or release controls. Implementation follows approved intent through
failing-first tests and code after its ordinary admission checks. Existing
coherence reporting remains soft-blocking under LID-RUNS-003.
