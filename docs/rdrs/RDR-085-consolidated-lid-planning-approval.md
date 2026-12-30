# RDR-085: Consolidated LID Planning Approval

## Metadata

- Date: 2026-12-06
- Status: Accepted
- Owner decision: viamin explicitly approved RDR-085 in the Codex session on
  2026-12-06 ("the rdr is approved"), identifying PR #6159 revision
  `8c03001a250b5bbc758880b31ee7263f2502196a`.
- Prior RDR impact: RDR-051, RDR-066, RDR-067, RDR-077, RDR-078 and RDR-080.
- Implementation and closeout: [#6158](https://github.com/viamin/paid/issues/6158).

## Problem

LID separates design, requirements, tests and code so each step remains linked
back to user intent. Its vendored workflow also requires a user stop at each
phase boundary. Repeated approvals can ask a user to judge partial artifacts
before the full proposal is visible.

Paid's existing Full and Scoped modes describe coverage. Calling them Strict
and Lightweight would mix coverage with approval frequency and imply weaker
requirements. Approval timing needs its own vocabulary and policy.

## Recommendation and serious alternatives

Keep **LID coverage** independent from **Planning approvals**:

| Setting | Choices | Meaning |
| --- | --- | --- |
| LID coverage | Entire repository / Selected paths | Existing Full / Scoped semantics and stored values remain stable; disabled remains available. |
| Planning approvals | At each stage / Consolidated final approval | Review intermediate planning stages, or review one complete planning package before implementation. |

Retain stage approvals as the default for existing and new projects. In
consolidated mode the agent may draft HLD, LLD and EARS updates, perform edge
audits, and record provisional decisions and alternatives without routine
intermediate approval stops. The final package includes a concise decision
summary, unresolved assumptions, risks, verification strategy and links to the
actual artifacts. The user can approve, reject or request changes.

Agent proposals remain proposals until an authorized user approves the exact
plan revision and scope. A source document's authorship does not make an
agent's extension of it approved. Essential missing information, contradictory
constraints and choices outside delegated planning authority still require
early clarification. The agent must not invent answers to avoid a pause.

Approval permits the ordinary implementation process to proceed within its
existing authority. Failing-first tests, traceability, coherence reporting and
review obligations remain. A material change to approved intent reopens
bounded approval; editorial corrections do not automatically require a new
review. Rejected, missing or stale approval cannot authorize implementation.
Planning approval does not itself approve an RDR, grant spending authority,
waive failed checks, authorize merge or authorize deployment.

Serious alternatives:

- **Keep only stage approvals.** Preserves frequent correction but cannot meet
  the request to assess a complete proposal before repeated interruptions.
- **Rename Full/Scoped to Strict/Lightweight.** Reject: coverage and approval
  timing are independent, and both workflows retain the same LID artifacts.
- **Make consolidated approval the default immediately.** Reject: silently
  changes existing expectations before revision binding and usability are proven.
- **Remove final approval as well.** Reject: changes decision authority rather
  than consolidating planning feedback.

## Load-bearing assumptions

| Assumption | Status | Verification method | Concrete evidence or plan | If wrong |
| --- | --- | --- | --- | --- |
| A complete package is practical to review without losing essential early clarification. | Partially evidenced; practical review unresolved | Two bounded planning walkthroughs and inspectable feedback. | [W1 and W2](../experiments/lid-planning-approval/walkthroughs.md) retain briefs, proposed arrow artifacts, decisions, questions and outcomes. Agent construction is demonstrated; actual owner usability feedback is not supplied. | Retain stage approvals or narrow eligible planning work. |
| Existing approval and conformance capabilities can bind this workflow to exact intent revisions. | Feasible at planning-model scope; integration unimplemented | Source mapping and revision/state prototype. | [Shared capability map](../intent/lid-aware-agent-runs/lid-aware-agent-runs-design.md#shared-capability-handoff) identifies reuse and missing atomic rechecks; [executable model](../experiments/lid-planning-approval/model.test.mjs) exercises approval, rejection, drift and races as serialized transitions. | Revise integration design before Final if shared capabilities cannot support the subject without changing authority. |
| Repository instruction authority can be reconciled without silently overriding mandatory stops. | Constraint verified; explicit opt-in mechanism specified | Inspect vendored workflow and define supported version negotiation. | [Proposed overlay contract](../intent/lid-aware-agent-runs/lid-aware-agent-runs-design.md#repository-instruction-precedence-and-proposed-overlay) requires owner adoption and retains stage stops on conflict; implementation and activation remain future work. | Keep stage approvals for conflicting repositories. |

## Prior-RDR impact

| Pair | Governing contract and resolution | LLD owner |
| --- | --- | --- |
| 085 / 051 | Keep shipped detection, Full/Scoped semantics, docs-only artifacts, correction loop and soft coherence. Consolidation adds timing only; no override. | [LID-aware runs](../intent/lid-aware-agent-runs/lid-aware-agent-runs-design.md). |
| 085 / 066 | Reuse feature authorization/readiness, immutable approval revisions and merged-design release. Editorial planning correspondence cannot waive exact current-head feature approval. Do not silently enroll standalone or confidence-driven work into whole-feature approval. No override. | [Feature approval](../intent/feature-approval/feature-approval-design.md); planning package correspondence stays in LID-aware runs. |
| 085 / 067 | Approved product scope changes require design amendment and conformance; a planning approval or editorial verdict cannot issue a product-scope exception. No override. | [Approved-intent amendment](../intent/approved-intent-amendment/approved-intent-amendment-design.md) and [merge guard](../intent/approved-intent-merge-guard/approved-intent-merge-guard-design.md). |
| 085 / 077 | Shared effective phase policy governs execution and keeps its rollout guard. Planning approval is an additional prerequisite, not a phase grant; caller-owned safety gates still apply. No override. | [Automation phases](../intent/automation-phases/automation-phases-design.md). |
| 085 / 078 | Bounded consent, same-work lineage, exclusive stop and reassessment govern delegated execution. Package approval cannot expand or revive that consent. No override. | [Bounded phase authorization](../intent/bounded-phase-authorization/bounded-phase-authorization-design.md). |
| 085 / 080 | Settled-intent delegation requires current evidence and policy; provisional choices remain unsettled. Switching planning mode cannot enable downstream delegation or refresh stale evidence. No override. | [Project delegation](../intent/project-delegation/project-delegation-design.md). |

No predecessor is narrowed or overridden. The editorial clarification preserves
an existing stricter feature-release contract; it does not change the accepted
recommendation's independent authority boundaries. Upstream LID 1.3.0 still
requires its mandatory stops. The supported Paid overlay is a future opt-in
contract, not an assertion of existing upstream configuration support.

## Rollout Guard

Docs-only now. Runtime delivery uses a project configuration gate: stage
approvals remain the default; consolidated approval requires explicit selection
and reconciled repository policy. Returning to stage approvals is the rollback
path and must not erase pending decisions or retroactively approve work.
Do not convert in-flight planning silently. The setting remains as a durable
choice after closeout; changing its default requires a separate decision.

## Minimum viable validation

Before Final, demonstrate a bounded planning-only walkthrough and a
revision/state prototype for approval, rejection, essential clarification and
material source changes. Record exact artifacts, results and owner feedback;
the retained [planning evidence](../experiments/lid-planning-approval/README.md)
distinguishes completed model checks from unresolved practical review evidence.

Implementation acceptance then exercises both approval policies across Full,
Scoped and disabled LID, native and external-agent surfaces, stale/duplicate
responses, rejection and reapproval. Record the tested revision and actual
devcontainer results; no production environment currently exists.

## LID handoff

- HLD: [human-final-say platform boundary](../high-level-design.md); reconciled
  to Accepted, not Final, with explicit repository adoption and shared authority.
- Owning LLD: [LID-aware agent runs](../intent/lid-aware-agent-runs/lid-aware-agent-runs-design.md#proposed-planning-approval-policy).
- EARS: [LID-RUNS-008 through LID-RUNS-013](../intent/lid-aware-agent-runs/lid-aware-agent-runs-specs.md#proposed-planning-approval-policy).
- Repository procedure: [vendored workflow](../lid/workflow.md) remains intact;
  any extension belongs in an explicitly reconciled Paid-owned contract.
- Implementation prerequisite: Blocked by Final RDR-085 and merged
  LID-RUNS-008 through LID-RUNS-013 EARS claims. Issue #6158 owns implementation
  and criterion-level closeout and must remain excluded from auto-pick until eligible.

## Finalization record

**Outcome: Accepted, not Final.** The owner acceptance remains valid for the
unchanged recommendation. This record supplies the required finalization analysis;
it does not assert that every prerequisite has been satisfied.

1. **Contradictions and resolutions.** Vendored mandatory phase stops conflict
   with a Paid setting interpreted as automatic override: require explicit
   repository-owner adoption of the versioned overlay and fail back to stage
   stops. Editorial carry-forward conflicts with exact-head feature release if
   read as blanket approval inheritance: preserve that release check. Shared
   approval services exist, but reads before the model lock do not prove the
   new atomic package transition: specify current-fact rechecks. Proposed intent
   is now distinguished from shipped behavior across HLD/LLD/EARS.
2. **Assumption evidence.** The table above links actual retained evidence and
   failure consequences. W1 demonstrates package construction; W2 retains an
   essential question without inventing its answer. Practical review remains
   unresolved. The model establishes serialized state consistency, not live
   authorization, database concurrency, semantic assessment quality or UI usability.
3. **Decisive proof in scope.** The [experiment](../experiments/lid-planning-approval/README.md)
   maps each criterion to its smallest check before model construction. Ten
   focused checks exercise stage defaults, repository conflict, approval,
   rejection, duplicate/conflicting responses, stale identity, source materiality,
   unknown assessment and policy rollback. Source inspection identifies the
   integration seam rather than inferring enforcement from prompt text. These
   are necessary planning evidence, not sufficient Final or delivery proof.
4. **Cross-component effects.** The pairwise table records each predecessor and
   owning LLD. Planning owns package identity/correspondence; existing feature,
   conformance and effective-policy services own authorization and release.
   Native/API/MCP surfaces must share that contract. No runtime, configuration,
   vendored procedure or feature policy was changed by this planning work.
5. **Proportionality.** Authority and six predecessor contracts justify retained
   walkthroughs, a state model, a separate read-only edge probe and explicit
   evidence limits. Components, state transitions and identity live in the LLD;
   observable obligations remain LID-RUNS-008–013, unchecked until implementation.
   This avoids expanding the RDR into a competing implementation specification.

**Concrete remaining Final condition (#6177):** attach inspectable practical
review evidence for the complete-package assumption and resolve any resulting
feedback; record the relevant component-owner review of the proposed shared
approval/overlay handoff required by the authoring contract. Do not re-request
acceptance of the unchanged recommendation. Any material recommendation change
needs explicit acceptance of its new revision. Unavailable PR-review access is
not evidence of acceptance or rejection. Keep this condition visible rather than
converting agent-written walkthroughs into human evidence.

Issue #6158 remains blocked by Final RDR-085 and merged LID-RUNS-008–013 claims.
Its inspected dependency block requires Acceptance of #6159 and Acceptance of
the finalization issue. Its live labels were `enhancement` and `P2`: the body mentions a tracking
label, but that label was absent at inspection. No label was removed or fabricated
and no execution eligibility was granted. After Final and merge, normal controls
must reconcile that stale label description and verify actual eligibility; a
merged planning document alone does not release work. #6158 remains open and owns
runtime implementation and criterion-level closeout.

## Closeout and post-mortem trigger

Issue #6158 owns criterion-level closeout against the final accepted claims,
including guard, rollback and surface-parity evidence. After the first ten
completed consolidated planning reviews, inspect rejection/reapproval,
missed-clarification and unauthorized-continuation evidence and record whether
the policy needs revision. This later review cannot substitute for closeout.
