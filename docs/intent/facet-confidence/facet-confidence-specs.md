# EARS Specs: Facet Confidence

Status: P05 implements the durable facet/evidence and prerequisite-map foundation
for `001` and `008`; P06 implements assessment generation and persisted chat
context for `002`–`005`, `012`–`014`; P08 implements `006` and `007`; P09
implements `009` through `012`. The RDR-070 corpus deliverable (#4573)
implements `016`–`018`: the frozen assessment corpus, per-run provenance, and
outcome metrics machinery; operator-executed measured runs remain pending and
the worksheet records them as not established. The closeout evaluation entry
point (#4596) implements `020`–`021`: the Inbox packet and the persisted
blinded reference-judgment flow over the frozen corpus.

- [x] **FACET-CONFIDENCE-001** — When assessing a feature or issue facet, Paid SHALL represent intent certainty and technical confidence separately on a 0–100 scale and SHALL represent unknown values explicitly rather than inventing human intent.
  *Tests:* `spec/models/feature_intent_facet_assessment_spec.rb`.
  *Code:* `app/models/feature_intent_facet_assessment.rb`.
- [x] **FACET-CONFIDENCE-002** — When an agent produces a facet assessment, Paid SHALL record its evidence references, evidence revision, rubric/model version and concise explanation through the agent_harness interface.
  *Tests:* `spec/services/feature_intents/assess_facet_spec.rb`.
  *Code:* `app/services/feature_intents/assess_facet.rb`, `app/jobs/feature_intents/assess_facet_job.rb`.
- [x] **FACET-CONFIDENCE-003** — When human statements contradict earlier directions, Paid SHALL preserve attribution, honor explicit corrections over superseded evidence, and ask for clarification of unresolved disagreement rather than count statements as votes.
  *Tests:* `spec/services/feature_intents/challenge_facet_assessment_spec.rb`, `spec/services/feature_intents/assess_facet_spec.rb`.
  *Code:* `app/services/feature_intents/challenge_facet_assessment.rb`, `app/services/feature_intents/assess_facet.rb`.
- [x] **FACET-CONFIDENCE-004** — When assessing intent certainty, Paid SHALL NOT treat repeated agent suggestions, duplicated evidence or incidental UI interactions as additional human agreement.
  *Tests:* `spec/services/feature_intents/ingest_facet_evidence_spec.rb`, `spec/services/feature_intents/assess_facet_spec.rb`.
  *Code:* `app/services/feature_intents/ingest_facet_evidence.rb`, `app/services/feature_intents/assess_facet.rb`.
- [x] **FACET-CONFIDENCE-005** — When a user challenges an assessment in chat, Paid SHALL retain the challenge as evidence and reassess the affected facets with a visible explanation.
  *Tests:* `spec/services/feature_intents/challenge_facet_assessment_spec.rb`, `spec/services/chat_sessions/build_system_prompt_spec.rb`.
  *Code:* `app/services/feature_intents/challenge_facet_assessment.rb`, `app/services/chat_sessions/build_system_prompt.rb`.
- [x] **FACET-CONFIDENCE-006** — When uncertainty admits distinguishing questions, Paid SHALL ask context-appropriate comparative questions and allow conditional, both/neither and free-text answers.
  *Tests:* `spec/services/chat_sessions/build_system_prompt_spec.rb`.
  *Code:* `app/services/chat_sessions/build_system_prompt.rb`.
- [x] **FACET-CONFIDENCE-007** — When persisting a durable preference, Paid SHALL require an explicit user statement and an explicit or clarified scope, retain its provenance, and permit authorized inspection, correction and deletion; it SHALL NOT infer durable preferences from behavior.
  *Tests:* `spec/mcp/tools/save_explicit_preference_spec.rb`, `spec/models/explicit_preference_spec.rb`, `spec/services/chat_sessions/build_system_prompt_spec.rb`, `spec/services/explicit_preferences/persist_spec.rb`, `spec/services/explicit_preferences/context_spec.rb`.
  *Code:* `app/mcp/tools/*explicit_preference.rb`, `app/models/explicit_preference.rb`, `app/services/chat_sessions/build_system_prompt.rb`, `app/services/explicit_preferences/`.
- [x] **FACET-CONFIDENCE-008** — When an issue's material prerequisites are mapped, Paid SHALL retain the agent's mapping rationale and coverage assessment, including relevant design documents, and SHALL NOT consider an unassessed empty mapping ready.
  *Tests:* `spec/models/feature_intent_issue_prerequisite_mapping_spec.rb`, `spec/models/feature_intent_issue_prerequisite_spec.rb`.
  *Code:* `app/models/feature_intent_issue_prerequisite_mapping.rb`, `app/models/feature_intent_issue_prerequisite.rb`.
- [x] **FACET-CONFIDENCE-009** — When evaluating initial issue readiness, Paid SHALL require each material facet's known intent and technical scores to meet their respective project thresholds without averaging across facets or requiring unrelated feature facets to pass.
- [x] **FACET-CONFIDENCE-010** — When confidence settings are initialized, Paid SHALL default intent and technical thresholds to 80/100 each and SHALL permit independently authorized, audited project configuration within 0–100.
- [x] **FACET-CONFIDENCE-011** — When assessing a research issue, Paid SHALL assess clarity and feasibility of its investigation scope rather than require certainty about the implementation answer the investigation seeks.
- [x] **FACET-CONFIDENCE-012** — When an assessment is invalid, fails, or targets superseded evidence, Paid SHALL NOT apply it as a current passing assessment and SHALL expose the unresolved assessment state.
- [x] **FACET-CONFIDENCE-013** — When presenting assessments or constructing builder context, Paid SHALL include both scores and relevant evidence summaries and SHALL distinguish expressed intent, inferred fit and demonstrated feasibility.
  *Tests:* `spec/services/feature_intents/admitted_intent_context_spec.rb`.
  *Code:* `app/services/feature_intents/admitted_intent_context.rb`, `app/services/prompt_assembly/sections/admitted_intent.rb`.
  *Tests:* `spec/services/chat_sessions/build_system_prompt_spec.rb`.
  *Code:* `app/services/chat_sessions/build_system_prompt.rb`.
- [x] **FACET-CONFIDENCE-014** — While displaying Inbox or chat state, Paid SHALL read persisted assessments without making per-entry synchronous LLM calls.
  *Tests:* `spec/services/chat_sessions/build_system_prompt_spec.rb`.
  *Code:* `app/services/chat_sessions/build_system_prompt.rb`.
- [x] **FACET-CONFIDENCE-015** — For confidence-driven features, when project thresholds or facet evidence change after a run starts, Paid SHALL route resulting findings through the confidence-driven delivery policy without using this change alone to pause that run.
  *Tests:* `spec/services/design_amendments/evaluate_impact_spec.rb`, `spec/services/feature_intents/admitted_intent_context_spec.rb`.
  *Code:* `app/services/design_amendments/evaluate_impact.rb`, `app/services/feature_intents/admitted_intent_context.rb`.
- [x] **FACET-CONFIDENCE-016** — When the facet-confidence rubric is evaluated, Paid SHALL provide a frozen, versioned representative corpus covering provisional direction, explicit corrections, repeated agent suggestions, collaborator disagreement, unknown intent with strong technical evidence, strong intent with weak feasibility, research scope, and the 79/80 threshold boundary, with per-case attributable evidence, thresholds, expected outcome bands, and selection rationale retained in the repository.
  *Corpus:* `docs/intent/facet-confidence/assessment-corpus-manifest-v1.yml`.
  *Code:* `lib/facet_confidence/assessment_corpus_ledger.rb`.
  *Tests:* `spec/lib/facet_confidence/assessment_corpus_ledger_spec.rb`.
- [x] **FACET-CONFIDENCE-017** — When a corpus assessment run is recorded, Paid SHALL retain the corpus version and content digest, rubric version, model version, and input evidence revision alongside the run outcome, SHALL serialize covered-case checking, provider dispatch, validation and appending so concurrent invocations cannot spend a provider call on an already-covered case or corrupt the ledger, SHALL reject a second run of identical case input as a replay of certainty except for an explicit retry of the immediately preceding failed operational attempt, and SHALL require a re-run at a correction revision to cite the matching correction event.
  *Code:* `lib/facet_confidence/assessment_corpus_ledger.rb`, `app/services/facet_confidence/corpus_runner.rb`, `lib/tasks/facet_confidence.rake`, `bin/facet-confidence-assessment-evaluation`.
  *Tests:* `spec/lib/facet_confidence/assessment_corpus_ledger_spec.rb`, `spec/services/facet_confidence/corpus_runner_spec.rb`, `spec/bin/facet_confidence/assessment_evaluation_cli_spec.rb`.
- [x] **FACET-CONFIDENCE-018** — When corpus runs and their follow-ups are recorded, Paid SHALL report false readiness, unnecessary clarification, human corrections, assessment cost, and downstream rework per case and in aggregate, and SHALL treat threshold or rubric tuning proposals as unevaluated until these outcome metrics are complete, never justified by throughput alone.
  *Code:* `lib/facet_confidence/assessment_outcome_report.rb`, `bin/facet-confidence-assessment-evaluation`.
  *Evidence:* `assessment-evaluation-2026-10-23/outcome-worksheet-2026-10-23.md` records the operator-measured values; measured runs stay pending operator assessment execution.
  *Tests:* `spec/lib/facet_confidence/assessment_outcome_report_spec.rb`.
- [x] **FACET-CONFIDENCE-019** — When an authorized operator responds to an open feature-decision Inbox item, Paid SHALL persist the explicit statement, actor, and resolution on that existing decision and trigger the established clarity reassessment; it SHALL reject blank, stale, or over-500-character submissions, SHALL NOT truncate a submitted draft, SHALL NOT infer structured choices from decision prose, and SHALL NOT treat the response as feature approval or execution authorization.

- [x] **FACET-CONFIDENCE-020** — When a partial-closeout Inbox item requires a facet-confidence closeout evaluation, Paid SHALL display the frozen corpus, rubric, model, input and source revisions with a Start/Resume control that starts or resumes one persisted evaluation for that item's originating closeout, pinned to the frozen corpus digest and the closeout's recorded source revision; a changed corpus digest or recorded source revision SHALL start a new evaluation generation that supersedes the old one instead of mutating or refreezing it; if the closeout records unresolved blockers, it SHALL display each blocker's recorded owner and recovery route rather than represent the evaluation as ready. Starting or completing this evaluation SHALL NOT close the source issue, enable delivery, or change the 80/80 defaults.
  The Inbox, the linked evaluation form, and the linked evaluation detail and report screens SHALL use action-oriented reference-judgment copy without showing internal design-record identifiers.
  *Tests:* `spec/services/facet_confidence/closeout_evaluation_packet_spec.rb`, `spec/services/facet_confidence/closeout_evaluation/start_spec.rb`, `spec/requests/projects/facet_confidence_evaluations_spec.rb`.
  *Code:* `app/services/facet_confidence/closeout_evaluation_packet.rb`, `app/services/facet_confidence/closeout_evaluation/start.rb`, `app/services/facet_confidence/closeout_evaluation/compile_report.rb`, `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`.
- [x] **FACET-CONFIDENCE-021** — When an operator elects an optional facet-confidence closeout evaluation, the operator who started it SHALL be its sole reference judge and SHALL record one blinded reference judgment per corpus case (verdict status, intent band, technical band, readiness, one cited evidence reference, and reason); the corpus shape, selection rationale, and frozen expectations SHALL stay hidden until every case is labeled and the judge freezes the reference set, and the compiled report comparing the frozen judgments with the frozen expected bands SHALL be retained on the evaluation and reachable from the originating Inbox item.
  After unblinding, Paid SHALL preserve every frozen judgment and compiled report while allowing that same judge to append an attributable, reasoned correction with its own complete judgment and cited evidence.
  *Tests:* `spec/services/facet_confidence/closeout_evaluation/record_label_spec.rb`, `spec/services/facet_confidence/closeout_evaluation/freeze_labels_spec.rb`, `spec/requests/projects/facet_confidence_evaluations_spec.rb`.
  *Code:* `app/services/facet_confidence/closeout_evaluation/`, `app/controllers/projects/facet_confidence_evaluations_controller.rb`, `app/views/projects/facet_confidence_evaluations/`.
- [x] **FACET-CONFIDENCE-022** — When an Action Required notification is explicitly marked as a facet-confidence closeout evaluation and its source resolves to the notification subject or its parent, Paid SHALL translate the escalation into plain language in both the Inbox list and detail, show recorded and remaining judgments for the current corpus generation, and offer the state-specific authorized evaluation action while preserving validated Inbox context; an operator other than the evaluation's sole judge SHALL receive a view-only action and no judgment controls. Paid SHALL present generic remediation with no evaluation action when the typed source is missing or unrelated, SHALL not infer this workflow from notification prose, and SHALL retain generic remediation rendering for unmarked notifications.
  *Tests:* `spec/services/facet_confidence/closeout_evaluation/start_spec.rb`, `spec/requests/inbox_spec.rb`, `spec/requests/projects/facet_confidence_evaluations_spec.rb`.
  *Code:* `app/services/facet_confidence/closeout_evaluation/inbox_escalation.rb`, `app/services/inbox/queue.rb`, `app/services/partial_closeouts/reconcile.rb`, `app/views/dashboard/_inbox_detail_action_required.html.erb`, `app/views/projects/facet_confidence_evaluations/_labeling.html.erb`.
- [x] **FACET-CONFIDENCE-023** — When a facet-confidence closeout evaluation freezes a complete reference set and retains its report, Paid SHALL attach the report's actor, report digest, source revision, and per-occurrence sufficient or stale disposition only to its current, explicitly typed originating prerequisite occurrence, bound to its collection owner and durable occurrence identity. It SHALL locate that occurrence on whichever active prerequisite notification carries it (including another owner's notification after reassessment moves it), and type it at the occurrence level rather than by a notification-wide marker. It SHALL leave a different collection child's occurrence for the same parent and revision untouched. It SHALL resolve the notification only when every current occurrence remains sufficient; a changed source revision SHALL remain stale and held, and the typed Inbox entry SHALL offer the Start control for a new evaluation generation once the closeout's recorded revision moves, instead of linking only the stale frozen report. This reconciliation SHALL neither close the source issue, attest whole-issue acceptance, enable enforcement, nor convert the sole-reference-judge assurance into independent production evidence.
  *Tests:* `spec/services/facet_confidence/closeout_evaluation/freeze_labels_spec.rb`, `spec/services/facet_confidence/closeout_evaluation/reconcile_report_spec.rb`.
  *Code:* `app/services/facet_confidence/closeout_evaluation/reconcile_report.rb`, `app/services/facet_confidence/closeout_evaluation/freeze_labels.rb`, `app/models/notification.rb`.

- [x] **FACET-CONFIDENCE-024** — When a typed facet-confidence reference-collection prerequisite is explicitly attributed to exactly one open native child of a partial closeout, Paid SHALL offer a collection entry point bound to that child, the parent source revision, the frozen corpus, and its authorized sole judge before unrelated downstream measurement or parent closure completes. The typed child-subject entry's form, Start/Resume action and current-generation progress SHALL resolve that same parent-owned evaluation; missing or ambiguous source identity SHALL fail closed. The collection entry point SHALL retain unrelated admission blockers on the parent and every admission blocker on the owning child, except parent child-work and prerequisite blockers composed solely of the named collection child and its explicitly dependent measurement work, and SHALL not apply to untyped, external, ambiguous, or unrelated child work; freezing reconciles only the typed prerequisite occurrence after complete valid blinded judgments are retained.
  Source binding SHALL retain occurrence-level workflow identity in mixed
  notifications without a notification-wide workflow marker, reject malformed
  source numbers, and preserve unrelated admission blockers.
  *Tests:* `spec/services/facet_confidence/closeout_evaluation/reference_collection_spec.rb`, `spec/requests/projects/facet_confidence_evaluations_spec.rb`.
  *Code:* `app/services/facet_confidence/closeout_evaluation/reference_collection.rb`, `app/services/facet_confidence/closeout_evaluation/start.rb`, `app/services/facet_confidence/closeout_evaluation/inbox_escalation.rb`, `app/controllers/projects/facet_confidence_evaluations_controller.rb`.

- [x] **FACET-CONFIDENCE-025** — Paid SHALL support automated corpus
  assessment and factory work without human reference judgments. Human
  reference evaluation SHALL be optional feedback; its absence SHALL NOT be
  a required factory-delivery or RDR-closeout prerequisite. Paid SHALL retain
  truthful human-evidence provenance and unmeasured outcomes and SHALL honor
  an explicit owner withdrawal through the ordinary prerequisite release path.
  *Tests:* `spec/services/facet_confidence/corpus_runner_spec.rb`,
  `spec/models/notification_spec.rb`.
  *Code:* `app/services/facet_confidence/corpus_runner.rb`,
  `app/models/notification.rb`.
