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

[RDR-085](../../rdrs/RDR-085-consolidated-lid-planning-approval.md) proposes
an independent project approval setting. This section is proposed intent,
tracked by [#6158](https://github.com/viamin/paid/issues/6158); shipped behavior
above is unchanged until acceptance, Final handoff and implementation.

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

Before Final, specify lifecycle ownership, artifact identity, revision binding,
materiality/unknown handling, policy changes during a run, concurrent responses,
retry behavior and the supported repository-policy overlay. Reconcile RDR-066/067
and phase/delegation owners instead of building parallel approval machinery.
Keep vendored LID procedure intact. A conflicting mandatory repository stop remains
binding unless an authorized supported policy explicitly reconciles it.

Plan approval does not expand execution authority or alter test-first, coherence,
merge, budget or release controls. Implementation follows approved intent through
failing-first tests and code after its ordinary admission checks. Existing
coherence reporting remains soft-blocking under LID-RUNS-003.
