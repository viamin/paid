# Bounded planning walkthroughs

Date: 2026-12-29. Performed by the agent in the isolated Paid run container.
These are retained hypothetical planning inputs and agent-produced outputs,
not user approvals, recordings of a user study, or runtime acceptance tests.
The accepted recommendation remains the one identified in RDR-085 metadata.

## W1: well-defined display change

**Input brief:** In the project settings detail, display LID coverage and planning
approval mode as separate read-only fields. Keep stored coverage unchanged. Do
not add a write action or change execution. Assume for this exercise a supported,
explicit repository overlay covering the settings paths. Existing full coverage
and absent approval configuration are the source facts.

**Proposed linked package:**

| Artifact | Proposed content | Trace |
| --- | --- | --- |
| HLD | Human-final-say retains independent coverage and approval timing. | Existing Human Final Say boundary. |
| LLD | Read one shared policy projection; absent mode renders stage approval; display unavailable source state rather than infer configuration. | LID-aware runs, shared surface contract. |
| EARS | For full coverage and absent approval configuration, display Entire repository and At each stage; no settings write or run transition occurs. | LID-RUNS-008 and 012. |
| Decision summary | Keep two labels; reject Strict/Lightweight because it conflates coverage and timing. | Proposed choice, sourced from accepted RDR recommendation. |
| Verification strategy | Future view/request test checks both labels, missing state and no writes; API/MCP projection test checks the same identities. | #6158 delivery, not executed here. |

**Edge audit:** What if the repository overlay disappears? Display stage fallback
and its reason. What if coverage is disabled? Show disabled coverage independently;
no consolidation or new execution authority. What if another user changes the
configuration while the detail is open? Refresh policy revision; the displayed
old revision cannot become a write credential.

**Result:** A bounded package can include all planning layers and verification
strategy without a routine intermediate choice. The agent found no essential
missing input in this intentionally narrow brief. This establishes package
constructibility only, not whether an owner finds the package practical to review.
No owner was asked to approve this hypothetical feature; no approval is recorded.

**Model trace:** `plan-a/project-1/work-1/policy-a/generation-1` is presented as
pending. The simulated authorized approval permits only the model admission
predicate, and an independent guard still denies admission. Reject instead returns
to drafting. Tests retain exact expected assertions in `model.test.mjs`.

## W2: ambiguous authority change

**Input brief:** “Make planning faster and skip the interruptions for our existing
projects.” Existing source: absent approval setting, full LID, vendored mandatory
phase stops, and no repository overlay declaration. The brief does not identify
whether it requests UI changes, future opt-in configuration, migration of active
work, or removal of final approval.

**Proposed linked package:**

| Artifact | Retained proposal | Blocking uncertainty |
| --- | --- | --- |
| HLD | Separate coverage from planning approval timing; retain human authority. | Removing final approval would contradict the accepted recommendation. |
| LLD | Stage default, optional supported overlay, immutable source/policy snapshot. | No authority to adopt overlay or migrate existing lineages. |
| EARS | Preserve stage behavior without explicit opt-in; block stale approval. | No observable migration claim can be written from this ambiguous brief. |
| Decision summary | Offer future opt-in for new planning; do not assume immediate conversion. | Proposed, not approved. |
| Verification strategy | Future tests cover absent overlay, policy drift and reject/reapproval. | Cannot establish the missing product choice. |

**Essential clarification retained:** Does “skip interruptions” mean consolidate
planning phases 1–4 while retaining final approval, and for which repositories
and future work? Existing work migration and changing the default require separate
explicit authority. This question is an output of the hypothetical walkthrough,
not an unanswered question secretly attributed to the actual owner.

**Result:** The package remains drafting with a blocking question, not ready for
approval. The agent neither filled in an answer nor activated a policy. The
experiment illustrates why consolidation still needs early clarification; it
does not show a real user's response or successful resolution of the ambiguity.

**Drift extension:** If the source later changes the work scope, approval of
`plan-a` cannot approve `plan-b`. A material verdict creates a new pending package;
unavailable or malformed assessment retains reassessment. An editorial verdict
alone does not satisfy the existing feature release's exact-head approval rule.
The model records these outcomes without calling a semantic model or classifying
real source text; verdicts are explicit fixture inputs.

## Feedback and review boundary

The owner acceptance supplied by #6177 and recorded in merged PR #6159 is actual
authority for the unchanged recommendation. No new owner walkthrough feedback
or component-owner handoff review was available to this run. The PR reviews
endpoint returned HTTP 403, so its contents were not inspected and no absence
of feedback is inferred from that failure. No new acceptance is fabricated.

A read-only LLD probe identified exact-head editorial drift, approval reads before
locking, package/source identity, rejection versus cancellation, unknown semantics,
response races, policy rollback and delivery-policy distinctions. The owning LLD
now addresses them; the probe is agent review, not component-owner acceptance.

The first assumption remains unresolved for practical owner review of a complete
package, as required by the accepted RDR's validation plan. The walkthroughs prove
only construction and clarification retention. Preserve stage approvals if that
assumption fails. The other assumptions now have a concrete capability map and
proposed overlay mechanism, but their production enforcement belongs to #6158.
