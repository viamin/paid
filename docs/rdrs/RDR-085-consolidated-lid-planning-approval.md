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
| A complete package is practical to review without losing essential early clarification. | Pending | Bounded planning walkthrough. | Use one well-defined change and one ambiguous change; retain proposed artifacts, questions and owner feedback before Final. | Retain stage approvals or narrow eligible planning work. |
| Existing approval and conformance capabilities can bind this workflow to exact intent revisions. | Pending | Read-only capability mapping and state-transition prototype. | Map RDR-066/067 and phase authorization to approval, rejection, source drift and material-change cases in the owning LLD; do not infer enforcement from prompts. | Revise scope and implementation design before Final. |
| Repository instruction authority can be reconciled without silently overriding mandatory stops. | Verified constraint; mechanism pending | Inspect vendored workflow and define explicit configuration precedence. | The workflow's three rules mandate phase stops; specify an authorized Paid-owned policy overlay or supported upstream configuration before Final. | Keep stage approvals for conflicting repositories. |

## Prior-RDR impact

- **RDR-051:** retain Full/Scoped detection, planning artifacts, coherence
  reporting and external-agent parity. Add an independent approval policy;
  do not redefine existing coverage values.
- **RDR-066:** reuse feature-intent approval lifecycle where applicable; the
  new workflow must not create a second competing approval record.
- **RDR-067:** preserve approved-intent conformance and invalidation on material
  change. Consolidation affects proposed planning, not approved scope.
- **RDR-077 / RDR-078:** effective phase policy and bounded authorization still
  govern execution. Plan approval cannot widen grants or inherit authority.
- **RDR-080:** project delegation remains governed by its settled-intent
  contract. Provisional agent choices cannot be treated as settled intent.

No predecessor is overridden by this proposal. Before Final, reconcile each
pair against current owning intent and identify any necessary narrowing for
owner review. This is a proposed Paid approval workflow, not a claim that
upstream LID 1.3.0 already supports skipping its mandatory stops.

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
these are planned validation, not completed tests.

Implementation acceptance then exercises both approval policies across Full,
Scoped and disabled LID, native and external-agent surfaces, stale/duplicate
responses, rejection and reapproval. Record the tested revision and actual
devcontainer results; no production environment currently exists.

## LID handoff

- HLD: [human-final-say platform boundary](../high-level-design.md); pending
  acceptance reconciliation, with no new runtime authority in this proposal.
- Owning LLD: [LID-aware agent runs](../intent/lid-aware-agent-runs/lid-aware-agent-runs-design.md#proposed-planning-approval-policy).
- EARS: [LID-RUNS-008 through LID-RUNS-013](../intent/lid-aware-agent-runs/lid-aware-agent-runs-specs.md#proposed-planning-approval-policy).
- Repository procedure: [vendored workflow](../lid/workflow.md) remains intact;
  any extension belongs in an explicitly reconciled Paid-owned contract.
- Implementation prerequisite: Blocked by Final RDR-085 and merged
  LID-RUNS-008 through LID-RUNS-013 EARS claims. Issue #6158 owns implementation
  and criterion-level closeout and must remain excluded from auto-pick until eligible.

## Finalization record

Accepted by the owner at the revision recorded above; not Final. Decisive
assumption validation, repository-policy precedence, revision binding and pairwise prior-RDR
reconciliation remain outstanding. The LLD and EARS below are proposed intent.
Finalization must record contradictions and resolutions, assumption evidence,
decisive proof, cross-component effects and review proportionality under the
[authoring contract](future-authoring-contract.md). Filing or merging this
proposal is not acceptance and does not change Paid's own current workflow.

## Closeout and post-mortem trigger

Issue #6158 owns criterion-level closeout against the final accepted claims,
including guard, rollback and surface-parity evidence. After the first ten
completed consolidated planning reviews, inspect rejection/reapproval,
missed-clarification and unauthorized-continuation evidence and record whether
the policy needs revision. This later review cannot substitute for closeout.
