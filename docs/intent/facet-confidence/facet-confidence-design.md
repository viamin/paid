---
parent: PAID
prefix: FACET-CONFIDENCE
---

# Facet Confidence

## Context

[RDR-070](../../rdrs/RDR-070-facet-confidence-and-clarification.md) defines
numerical judgments of evolving intent and feasibility. New claims are planned,
not implemented. Extend feature/question records; do not replace the canonical
repository design with a score database.

## Autonomous operation

Human reference judgments are optional feedback. Their absence does not block
factory operation, automated corpus assessment, delivery or RDR closeout. An
operator may elect the reference-evaluation workflow to improve outcomes; only
that voluntary evaluation requires its genuine human judge before it can be
reported as a completed human evaluation. Machine-generated judgments must
never be presented as independent human evidence. Missing human measurements
remain unmeasured; thresholds remain provisional policy judgments. The owner
withdrew #4662's mandatory collection requirement on 2026-12-17.

## Domain model

The implementation needs these responsibilities, not necessarily one table per
row:

| Concept | Required information |
|---|---|
| Facet | Subject feature/issue, design claim, question links, candidate directions |
| Evidence | Attributable statement/result, source, actor, time, supersession and textual context |
| Assessment | Separate intent/technical scores or unknown, explanation, evidence revision, rubric/model version |
| Issue prerequisites | Material facets/directions and relevant design artifacts with mapping rationale |
| Explicit preference | User's statement, user/project/feature scope as explicitly expressed, owner and source |

Use tenant isolation, foreign keys, indexed links and audit history for records
whose changes affect readiness. Extend existing decision links rather than
creating a disconnected question system. No new migration is included in this
design PR; implementation must use Rails generators.

## Assessment pipeline

Persist a human answer or investigation result, advance the evidence revision,
and enqueue assessment through `agent_harness`. Supply relevant prior intent,
candidate directions, explicit preferences and repository evidence. The result
contains bounded numeric scores, explanation, and source references. Validate
the response structurally and apply it only if its evidence revision is still
current. Duplicate evidence is idempotent. Failed or stale output does not
produce a passing assessment.

Unknown is distinct from zero and from 100. The rubric describes evidence
strength, not formulaic increments per answer. Human corrections replace
superseded statements; collaborator disagreement produces a targeted question.
Preserve old assessments for explanation, but readiness uses the applicable
current one. Assessors cannot mutate project thresholds to make their own
assessments pass.

## Clarification and preferences

Show a compact list of relevant facets, both scores and explanations in the
conversation. Ask discriminating questions about uncertainty; support A/B,
both/neither, conditions and free text. Selecting a response is evidence only
when it expresses an answer, not when merely previewing an alternative.

Feature-decision Inbox entries use the existing durable decision and
reassessment path. They render a single choice, multiple choice, or free text
only when the decision producer supplies that structured input contract; the
Inbox never derives choices from natural-language prose. Saving one statement
resolves only that decision with its human attribution and cannot approve a
feature or authorize execution. A stale response is rejected rather than
attached to a replacement decision.
Validation failures preserve the submitted draft for that same decision; a
successful response leaves unrelated open decisions and their drafts intact.
Drafts live in the operator's session, keyed by feature intent and decision,
so partial progress survives the redirected render, refreshes, and navigation;
responses are limited to 500 characters before submission to fit bounded cookie
storage. Only the draft whose decision was successfully saved is cleared.

Explicit preference persistence is separate from inference about current
intent. A statement's scope must be explicit or clarified. User-scoped settings
do not overwrite shared project choices. Inspection/correction/deletion uses
the same authorization as the equivalent setting. Deleting a preference stops
its future use; historical decision evidence remains attributable under normal
retention policy rather than being rewritten as if it never existed.

## Readiness handoff

For each issue, the agent proposes which facets materially constrain its scope
and which documents define it. An explicit coverage assessment prevents an
empty list from passing by vacuous truth. Structural code requires every
mapped prerequisite's intent and technical score to pass separate project
thresholds, default 80/80. Settings changes are authorized and audited. Pending,
failed and unknown assessments fail initial readiness with an explanation.

Do not evaluate the entire feature for every issue. Research work can proceed
with a clear investigation scope/method while dependent implementation waits.
Builders get every relevant active candidate direction with independent scores,
the admitted issue baseline and mapped design paths, and source summaries.
Human statements and corrections are expressed intent; repository facts and
experiment results are demonstrated feasibility. Inferred fit is a dedicated
structured assessment, labeled as such and never as a new expressed preference.
Missing evidence and scores remain unknown. After admission,
new findings follow the delivery segment rather than revoking the run.

## Decisions and alternatives

| Decision | Rationale | Alternative |
|---|---|---|
| Agent judgment, deterministic enforcement | Matches ZFC and permits semantic evidence review | Keyword/count scoring |
| Two axes for each facet/direction | Distinguishes desired behavior from feasible approach | Combined confidence |
| Unknown is explicit | Missing discussion is not approval or rejection | Fill missing scores with defaults |
| Minimum per prerequisite | Exposes blockers without holding unrelated scope | Average across the feature |

## Validation

Use a versioned evaluation corpus with provisional directions, corrections,
repeated agent suggestions, collaborator conflict, research scopes and strong
technical/unknown intent cases. Test evidence freshness, duplicate handling,
cross-tenant references and threshold boundaries deterministically. Report
human corrections, inappropriate releases, unnecessary clarification, cost
and later rework; do not optimize for rising scores alone.

The corpus is delivered as
[`assessment-corpus-manifest-v1.yml`](assessment-corpus-manifest-v1.yml)
(`facet-confidence-corpus-v1`), frozen against rubric `facet-confidence-v1`
and model `claude-sonnet-4-6`, including the 79/80 threshold-boundary shape.
`lib/facet_confidence/assessment_corpus_ledger.rb` validates the corpus,
binds every recorded assessment run to the corpus version/digest, rubric
version, model version, and input evidence revision, and rejects replays of
identical case input except an explicit retry of the immediately preceding
failed operational attempt. The runner holds the ledger lock while checking
coverage, dispatching an uncovered case, validating, and appending, so concurrent
invocations cannot spend a provider call on an already-covered case. A
re-run after a correction must cite that correction event as its evidence.
`lib/facet_confidence/assessment_outcome_report.rb`
computes false readiness, unnecessary clarification, human corrections,
assessment cost, and downstream rework against the frozen expected bands, and
blocks threshold/rubric tuning proposals on incomplete metrics — throughput
alone never justifies tuning. A `failed` run is an operational
(provider/runtime) failure rather than an assessment verdict: it is reported
separately as an operational failure and never counted as unnecessary
clarification, false readiness, or a band divergence. Operators record runs
and follow-ups through
`bin/facet-confidence-assessment-evaluation`; the current measured values are
recorded in
[`assessment-evaluation-2026-10-23/`](assessment-evaluation-2026-10-23/README.md)
and remain not established until the operator-executed runs exist.

## Closeout evaluation entry point

A partial-closeout Inbox item that needs this measurement renders its current
evaluation packet before an operator starts work: the originating work item,
project, accepted-design/source revision, frozen corpus digest, rubric and
model identities, and corpus input-evidence revisions. This is an operator
surface over the shipped corpus and reporting machinery, not a second corpus
or a readiness override.

The entry point is blocked until the closeout's recorded prerequisites resolve.
Each blocker is rendered with the owner and recovery route supplied by the
closeout status, so an operator can distinguish missing implementation from a
pending measured run. The packet deliberately says that scores are policy
assessments rather than calibrated probabilities, and that a completed
evaluation neither closes the source issue nor enables delivery or changes the
default 80/80 thresholds.

When a typed prerequisite occurrence is owned by one open native child, the
parent Inbox also exposes a reference-collection entry point. It binds the
evaluation to that child while retaining the parent as the source closeout and
source revision. The parent and owning child's closeout admission blockers
remain in force for collection, except for the named collection child and its
explicitly dependent measurement work. This permits the required evidence to
be collected before a downstream measurement child or final parent closure
completes. It does not bypass unrelated parent holds, arbitrary children, or
any other blocker on the owning child. Ambiguous or untyped child work has no
collection entry point.

The typed child-subject Action Required entry resolves the occurrence's source
closeout within the same project and native parent relationship. Its form,
Start/Resume action and current-generation progress use that parent-owned
evaluation; an unavailable, malformed or ambiguous source fails closed rather than
starting an unrelated child evaluation.
Source binding follows occurrence-level workflow identity even when a mixed
notification has no notification-wide workflow marker. Its generic presentation
does not discard collection history or relax unrelated admission blockers.

Start/Resume begins one persisted evaluation per originating closeout, pinned
to the frozen corpus digest and the closeout's recorded source revision:
repeated clicks resume the same evaluation, and a changed corpus digest or
recorded source revision is a new evidence generation that supersedes the old
record rather than mutating or refreezing it. The operator who starts the
evaluation is its
sole reference judge. They record one blinded reference judgment per corpus
case — verdict status, intent band, technical band, readiness, one cited
evidence reference, and a reason — while the case shape, selection rationale,
and frozen expectations stay hidden from the labeling surface; a judgment's
readiness must follow from its judged bands (no averaging across axes).
After unblinding, the sole judge may append a reasoned correction for a frozen
case. The original blinded judgment and compiled report remain unchanged; each
correction has its own actor, timestamp, full judgment, citation, and reason.
Freezing requires every case labeled (skips block), re-checks the corpus
digest, and compiles the reproducible report comparing the frozen judgments
with the frozen expected bands, including citation compliance for cases that
name required or forbidden evidence. The report is retained on the evaluation
and reachable from the originating Inbox item. Judgments and the report are
evidence only: they never close the source issue, enable delivery, or change
the 80/80 defaults.

When an operator elects this optional evaluation, its
durable workflow marker and resolved subject-or-parent source give the Action
Required list and detail shared plain-language copy, current-generation judgment
progress, and a state-specific action. The action starts, resumes, continues,
freezes, or opens the evaluation through the existing authorized project route
while preserving the validated Inbox context. A missing or unrelated typed source
falls back to generic remediation without an evaluation action. Operator-facing
labels explain the reference-judgment action without showing internal
design-record identifiers. An operator other than the evaluation's sole judge
gets a view-only action and no judgment controls. Other Action Required
notifications retain their generic remediation presentation; presentation
selection never infers a workflow from free-form notification text.

When that typed evaluation freezes its complete report, the system records the
report digest, sole judge, and pinned source revision against only its bound
typed prerequisite occurrence. The binding retains that occurrence's identity
as well as the collection owner. An occurrence is located on whichever active
prerequisite notification carries it — reassessment can move an occurrence onto
another owner's notification while its identity and source issue stay recorded
on the occurrence — and typing is decided per occurrence, so a merged
notification that also carries generic occurrences still reconciles its typed occurrence
while its release waits for every occurrence. It releases the notification only
if every current occurrence is sufficient at that revision; a changed revision
records stale evidence and retains the scheduling guard. A stale disposition is
recoverable rather than terminal: because the evidence generation is keyed by the recorded
source revision, a closeout whose evidence changed gets a fresh Start for the
new generation once its reassessment records the moved revision, and the typed
Inbox entry offers that Start instead of linking only the stale frozen report.
This prevents one collection child from releasing another child's prerequisite
for the same parent and revision. It uses the established
occurrence-level reconciliation path, refreshes its normal Inbox and
eligibility readers, and neither attests whole-issue acceptance nor enables
delivery.
