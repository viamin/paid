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
