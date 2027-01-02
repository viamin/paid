# EARS Specs: Partial-Closeout Recovery

> Testable claims for making stalled partial closeouts visible and
> recoverable (#4120). Status markers: `[x]` implemented · `[ ]` active gap ·
> `[D]` deferred. Each ID is a grep target (`grep -r PARTIAL-CLOSEOUT-001`).

- [x] **PARTIAL-CLOSEOUT-075** — When a current partial-closeout assessment
  identifies one source-retained agent-owned gap and its normal continuation
  prerequisites permit work, Paid SHALL record one bounded technical-choice
  admission and queue at most one implementation continuation for the gap's
  source and intent revisions. The admission SHALL retain the action-plan
  evidence separately from its authority fields, supplemental continuation
  evidence SHALL NOT supply a field the continuation service derives as
  authority, and Paid SHALL recheck, without
  writing another action-evaluation audit, the captured action, posture,
  enabled action class, policy signature, lineage, revisions, and the complete
  gap identity at dequeue. A delegated implementation continuation carrying its
  recorded gap identity SHALL require that captured admission even when its
  historical requester independently has ordinary run permission. A changed identity, authority withdrawal, explicit
  hold, project opt-out, or unavailable action SHALL cancel and supersede the
  queued continuation. It SHALL preserve the normal scoped continuation
  admission and dequeue guards, retain the prior evidence and remaining-work
  scope as evidence rather than an operator plan, and require one focused human
  decision for unavailable delegation or changed revisions. A prior closed
  owner SHALL not satisfy the criterion.
  *Code:* `app/services/partial_closeouts/advance.rb`,
  `app/services/partial_closeouts/implementation_authority.rb`,
  `app/services/issues/request_continuation.rb`,
  `app/services/agent_runs/recheck_issue_eligibility.rb`,
  `app/services/prompt_assembly/sections/continuation_context.rb`.
  *Test:* `spec/services/partial_closeouts/advance_spec.rb`,
  `spec/services/prompt_assembly/build_issue_prompt_spec.rb`,
  `spec/services/issues/request_continuation_spec.rb`,
  `spec/services/agent_runs/recheck_issue_eligibility_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-071** — When a bounded audit input was incomplete when
  it was assessed and the packet built now delivers it complete for the same
  source and approved-intent revisions, Paid SHALL admit one report-only
  assessment for that recovered input through the ordinary operator request
  and automatic sweep paths. The admission SHALL bind to the recorded
  incomplete coverage and the recovered merged PR identities, SHALL spend the
  source generation's existing attempt budget, and SHALL admit at most one
  assessment per recovered packet. Unchanged incomplete input, a drifted
  source or intent, an incomplete residual component, an already-complete
  current assessment, and an exhausted attempt budget SHALL NOT admit a
  recovery. A recovered input SHALL NOT satisfy a criterion, close the issue,
  resolve a human prerequisite, renew a spent native allowance, or authorize
  implementation.
  *Code:* `app/services/partial_closeouts/recovered_audit_input.rb`,
  `app/services/partial_closeouts/audit_refresh_needed.rb`,
  `app/services/partial_closeouts/auto_audit.rb`,
  `app/services/issues/request_continuation.rb`.
  *Test:* `spec/services/partial_closeouts/recovered_audit_input_spec.rb`,
  `spec/services/partial_closeouts/auto_audit_spec.rb`,
  `spec/services/issues/request_acceptance_audit_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-073** — When an isolated source-closure assessment
  fails after starting a runner, Paid SHALL retain only bounded, non-secret
  attempt provenance sufficient to distinguish setup, provider execution, and
  cleanup failure: the allowed phase durations and executor exit, signal,
  memory, OOM, and diagnostic-status fields. It SHALL retain neither provider
  output nor credentials. Missing historical provenance SHALL remain visibly
  unknown and SHALL NOT be reconstructed from a stop reason.
  *Code:* `app/services/llm/request.rb`,
  `app/services/partial_closeouts/acceptance_audit_failure.rb`.
  *Test:* `spec/services/partial_closeouts/acceptance_audit_failure_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-070** — When the system cancels an acceptance audit
  before execution because its governing authority was withdrawn, Paid SHALL
  record a typed deferral marker in the same run update as cancellation.
  Phase cancellations of non-audit work SHALL NOT carry this
  closeout-recovery marker.
  A sweep MAY admit a fresh report-only audit only through current authority
  and ordinary admission, preserving the cancelled run, consumed request and
  source-generation attempt budget. Restored delegated closure authority SHALL
  permit a fresh request with the current policy signature without restarting
  or rewriting the cancelled execution. Nondelegated audits SHALL report their
  actual phase blocker rather than a closure withdrawal that never occurred.
  An automatic, never-started pre-marker acceptance audit with the exact
  historical system-generated phase-disabled cancellation value MAY recover
  through those same guards. Other unmarked and intentional cancellations,
  and cancellations after execution started SHALL NOT be revived. Partial
  cancellation metadata SHALL merge with current persisted metadata under the
  run lock, preserving unrelated keys. Repeated sweeps SHALL retain one open request and one live
  audit; recovery SHALL NOT grant coding or closure authority.
  *Code:* `AgentRuns::RecheckIssueEligibility`, `AgentRun#cancel!`,
  `PartialCloseouts::AutoAudit`.
  *Test:* `spec/services/agent_runs/recheck_issue_eligibility_spec.rb`,
  `spec/services/partial_closeouts/auto_audit_spec.rb`,
  `spec/services/partial_closeouts/auto_audit_concurrency_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-066** — When Paid accepts a refreshed source-closure
  assessment, it SHALL bind the result to the complete criterion inventory from
  the current approved-intent revision, retaining stable criterion identities
  and revision provenance. First and revised-intent inventories SHALL be established
  by a separate source-intent semantic request before completion verdicts; a
  verdict SHALL NOT define its own completeness baseline. Every inventory criterion SHALL occur exactly once
  in the assessment. Before requesting a verdict, an acceptance audit SHALL
  retain a newly validated inventory separately from its assessment and
  diagnostics. Subsequent attempts SHALL reuse it only for the same issue
  and intent with valid identities and full recorded scope. Invalid checkpoints
  SHALL NOT contribute to scope. Extraction SHALL reject embedded NULs, duplicate
  trimmed identities and aggregate criterion text exceeding 64 KiB.
  The union of reviewed keys and recorded obligations SHALL fit the capacity
  before extraction. Reuse SHALL cover both sets. The inventory
  alone SHALL NOT supply an assessment or authorize closure. A missing,
  duplicate, reworded, or mismatched identity
  SHALL leave the assessment unresolved and SHALL NOT become acceptance by
  disappearance. Successful native validations may support their matching
  criteria but SHALL retain unrelated release, downstream-adoption, human, or
  external requirements. A changed source/intent revision SHALL require a
  fresh semantic assessment and preserve prior inventory history; a legacy
  or provenance-mismatched assessment is incomplete for automatic or owner
  closeout, is not an accepted projection, and its recorded inventory SHALL
  remain eligible for a bounded inventory refresh. For an unchanged intent
  revision, a fresh extraction SHALL receive and retain the union of recorded
  inventories and distinct criteria across every assessment for that revision,
  and SHALL be rejected when it omits or substitutes
  any criterion from that scope. A persisted bounded rejection diagnostic SHALL
  retain the omitted count and representative criterion labels. Extraction and
  verdict validation SHALL support up to 32 distinct criteria with a separate
  limit of ten follow-up gaps. Scope beyond the supported extraction bound
  SHALL remain unresolved, preserve every obligation, and report unavailable
  scope capacity before issuing a semantic request. Deterministic code validates inventory
  identity and completeness. Reused inventories and the final source-closing
  disposition and accepted read projection SHALL also retain the complete same-intent historical scope.
  A narrower provenance-bound record SHALL NOT retire an older obligation;
  omitted obligations SHALL be presented as unknown without rewriting the stored
  assessment. It SHALL request a normal bounded refresh without creating closure authority
  or resetting the evidence-generation attempt allowance. When the latest
  audit stopped before extraction because its recorded scope exceeded the
  limit and that same scope now fits, the sweep SHALL permit a fresh report
  through ordinary admission within the same evidence-generation allowance.
  When the latest failed audit records an out-of-memory kill at a positive
  memory limit below the now-supported limit for its reservation, the sweep
  SHALL permit the same bounded fresh admission. Missing diagnostics or an
  unchanged limit SHALL NOT grant this exception.
  The original failure SHALL remain counted and retain its status.
  A later transient failure SHALL remain eligible for bounded retry after
  backoff when the earlier capacity failure has been resolved.
  When the latest failure qualifies for capacity recovery and attempts remain,
  the Inbox SHALL identify the increased capacity and explain that admission
  is still required. It SHALL retain the stop reason when the allowance is spent.
  `agent_harness` remains the semantic assessor. Inventory lookup and closure
  decisions SHALL remain scoped to the source issue and its account/project.
  *Code:* `app/services/llm/analyze_partial_closeout.rb`,
  `app/services/partial_closeouts/assessment.rb`,
  `app/services/partial_closeouts/source_closure_disposition.rb`,
  `app/services/partial_closeouts/audit_refresh_needed.rb`,
  `app/services/partial_closeouts/auto_audit.rb`,
  `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`,
  `app/temporal/activities/run_acceptance_audit_activity.rb`.
  *Test:* `spec/services/llm/analyze_partial_closeout_required_criteria_spec.rb`,
  `spec/services/partial_closeouts/source_closure_disposition_spec.rb`,
  `spec/services/partial_closeouts/audit_refresh_needed_spec.rb`,
  `spec/services/partial_closeouts/assessment_spec.rb`,
  `spec/services/partial_closeouts/auto_audit_spec.rb`,
  `spec/views/dashboard/inbox_detail_navigation_intent_spec.rb`,
  `spec/services/issues/request_acceptance_audit_spec.rb`,
  `spec/temporal/activities/run_acceptance_audit_activity_spec.rb`,
  `spec/services/issues/auto_resolve_closeout_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-080** — When a current source criterion inventory is
  available for an assessment request, Paid SHALL provide a short unique
  request-local reference alongside each authoritative inventory entry and the
  semantic assessor SHALL return exactly one verdict for every reference. Paid
  SHALL resolve each reference to the original inventory ID and criterion text
  before applying existing validation and persistence rules, preserving the
  verdict's evidence, gap, and prerequisite fields. Missing, duplicate,
  unknown, or conflicting references SHALL reject the assessment without
  authorizing closure; stale inventory SHALL NOT authorize a changed intent.
  Assessments without an inventory, inventory extraction, reviewed required
  criteria, and previously stored assessments SHALL retain their existing
  paths. Failure diagnostics SHALL contain only bounded categories and counts,
  never raw model text.
  *Code:* `app/services/llm/analyze_partial_closeout.rb`.
  *Test:* `spec/services/llm/analyze_partial_closeout_required_criteria_spec.rb`,
  `spec/services/partial_closeouts/auto_audit_spec.rb`,
  `spec/services/issues/request_acceptance_audit_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-063** — When an authorized operator records a durable shared-delivery association from an open source issue to one same-account, same-project merged pull request, Paid SHALL bind the association to that pull request's canonical URL and immutable merged revision without changing its original parent or producer history. Only while that exact PR remains merged at that revision and the association is unrevoked SHALL `Issues::CloseoutEvidence` admit it as terminal delivery evidence and the eager queue suppress replacement implementation work; a changed, revoked, unmerged, cross-project, or otherwise mismatched association SHALL fail closed. SQL admission SHALL bind both referenced issue rows to the association project, including same-account cross-project attempts; freshness and evidence consumption SHALL independently reject legacy project mismatches. The association SHALL admit only the ordinary, bounded report-only acceptance-audit path; it SHALL not satisfy acceptance criteria, bypass closure gates, or infer authority from dependencies or issue text.
  *Code:* `app/mcp/tools/manage_shared_delivery_evidence.rb`,
  `app/models/shared_delivery_evidence_association.rb`,
  `app/services/issues/associate_shared_delivery_evidence.rb`,
  `app/services/issues/closeout_evidence.rb`.
  *Test:* `spec/models/shared_delivery_evidence_association_spec.rb`,
  `spec/mcp/tools/manage_shared_delivery_evidence_spec.rb`,
  `spec/services/issues/request_acceptance_audit_shared_delivery_evidence_spec.rb`,
  `spec/services/issues/closeout_evidence_spec.rb`,
  `spec/services/automation/strategies/auto_pick/default_candidate_source_spec.rb`,
  `spec/security/tenant_context_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-064** — When normal account-membership removal deletes
  a user who requested a queued or consumed acceptance audit, Paid SHALL retain
  the request, audit, and run lineage while nullifying only the historical
  requester reference. When it deletes a user who authorized shared-delivery
  evidence, Paid SHALL retain the association's account, project, source,
  producer, URL, revision, and revocation lineage while nullifying only the
  authorizer reference; that association SHALL no longer be current and SHALL
  fail closed for closeout evidence and audit admission. The same removal with
  a successor membership or no historical artifacts SHALL retain its existing
  behavior. Historical attribution SHALL NOT grant queued work execution
  authority after revocation.
  An authorized, confirmed operator revocation SHALL remain usable after the
  historical authorizer reference is nullified, preserving that row and allowing
  a separately authorized replacement association. New authorless associations
  and ordinary updates clearing a live authorizer SHALL remain invalid.
  When the requester survives in a successor account, current-authority denial
  SHALL still cancel the original queued run and supersede the request without
  rewriting its initiator or project. This historical-attribution exception
  SHALL NOT permit new cross-account initiation, resumption, or reassignment.
  Rollback of the nullifying migration SHALL refuse before changing foreign keys
  or tenant policy because missing historical attribution cannot be reconstructed.
  *Code:* `app/models/issue_continuation_request.rb`,
  `app/models/shared_delivery_evidence_association.rb`,
  `app/models/agent_run.rb`,
  `db/migrate/20261125140307_nullify_historical_actor_references_on_user_deletion.rb`,
  `app/models/user.rb`.
  *Test:* `spec/services/accounts/remove_membership_spec.rb`,
  `spec/models/shared_delivery_evidence_association_spec.rb`,
  `spec/models/agent_run_historical_initiator_spec.rb`,
  `spec/services/agent_runs/recheck_issue_eligibility_spec.rb`,
  `spec/migrations/nullify_historical_actor_references_on_user_deletion_spec.rb`,
  `spec/mcp/tools/manage_shared_delivery_evidence_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-056** — When a report-only acceptance-audit execution
  attempt under one logical audit identity — the issue plus the closeout-evidence
  source revision — fails transiently because transport or infrastructure was
  unavailable and left no usable assessment, Paid SHALL claim another bounded
  execution attempt for that same identity through the shared retry mechanism
  (`RetryableAttempts::RetryAttempt` with
  `AgentRuns::AcceptanceAuditRetryPolicy`),
  after bounded increasing backoff (30 minutes, then capped at 60 minutes)
  and within the effective project acceptance-audit maximum, defaulting to five
  total attempts per source revision, counting the initial audit and
  operator-requested attempts. The
  claim SHALL recheck, under the issue lock, that the failed attempt is still
  the current transient attempt, that terminal evidence has not changed the
  logical identity, that no continuation authorization is open, and that
  backoff has elapsed, and SHALL re-run the ordinary
  `Issues::RequestAcceptanceAudit` admission path so auto-pick, trust, pause,
  dependency, budget, and one-open-request guards stay authoritative; the
  superseded attempt SHALL be marked retried with recorded successor lineage,
  so sweep, delayed retry, and operator-requested audits are idempotent and
  cannot mint concurrent or unbounded audits. Paid SHALL classify a failure
  before counting it against any attempt budget: a completed substantive
  assessment — including one reporting unmet criteria — cancellation,
  authentication/configuration failure, budget exhaustion, rate-limit
  recovery, and every non-transient or indeterminate failure SHALL NOT be
  retried, and a stale retry after changed evidence SHALL be refused rather
  than publish a current-looking result. Retry exhaustion and the
  non-transient stop reasons SHALL remain visible with the attempt count and
  a supported operator action.
  *Code:* `app/services/agent_runs/acceptance_audit_retry_policy.rb`,
  `app/services/partial_closeouts/acceptance_audit_failure.rb`,
  `app/services/partial_closeouts/retry_acceptance_audit.rb`,
  `app/jobs/acceptance_audit_retry_job.rb`,
  `app/services/partial_closeouts/auto_audit.rb`,
  `app/temporal/activities/mark_agent_run_failed_activity.rb`,
  `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`.
  *Test:* `spec/services/agent_runs/acceptance_audit_retry_policy_spec.rb`,
  `spec/services/partial_closeouts/acceptance_audit_failure_spec.rb`,
  `spec/services/partial_closeouts/retry_acceptance_audit_spec.rb`,
  `spec/jobs/acceptance_audit_retry_job_spec.rb`,
  `spec/services/partial_closeouts/auto_audit_spec.rb`,
  `spec/temporal/activities/mark_agent_run_failed_activity_spec.rb`,
  `spec/requests/inbox_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-CONFIG-001** — Where a project has no acceptance-audit attempt override, Paid SHALL resolve `acceptance_audit_max_attempts` to five total attempts for both existing and new projects; when an authorized project updater saves an override, Paid SHALL accept only positive integers and SHALL restore the default when the override is cleared.
  *Tests:* `spec/models/project_acceptance_audit_allowance_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-CONFIG-002** — When an authorized user reads or changes a project's acceptance-audit maximum through project settings or Paid's project-settings tool, Paid SHALL expose the same effective value, validation and project-update authorization; unauthorized or cross-tenant requests SHALL NOT change the setting. When a terminal audit stops at the shared limit, the Inbox SHALL link authorized project updaters to that setting, show administrator guidance to other viewers, and SHALL NOT offer an audit request that the exhausted allowance cannot admit; an allocated queued or running audit SHALL NOT prompt a limit-change decision.
  *Tests:* `spec/models/project_acceptance_audit_allowance_spec.rb`, `spec/mcp/tools/get_project_spec.rb`, `spec/requests/inbox_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-CONFIG-003** — When a project's acceptance-audit maximum changes, Paid SHALL retain every counted audit for each issue and source-evidence revision, SHALL permit exhausted transient failures to resume through ordinary sweep and admission when the increased limit and existing backoff allow it, and SHALL refuse further admissions at or above a decreased limit without cancelling existing queued or running audits; approved-intent edits SHALL NOT reset the retained count.
  *Tests:* `spec/models/project_acceptance_audit_allowance_spec.rb`, `spec/services/partial_closeouts/auto_audit_concurrency_spec.rb`, `spec/services/partial_closeouts/auto_audit_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-CONFIG-004** — When Paid reports or admits an acceptance-audit retry, automatic sweeps, delayed jobs, operator requests and status projections SHALL use the current effective project maximum and the same source-generation attempt count; admission SHALL retain locked deduplication and current trust, dependency, pause, cost and execution-authority guards, SHALL NOT retry a usable semantic verdict to obtain a different result, and SHALL NOT renew acceptance-check mapping or post-push source-closure recovery allowances. Retry diagnostics SHALL preserve a substantive or authentication/configuration stop reason before considering allowance exhaustion, and status reads SHALL fetch only the newest audit independently of the configured attempt maximum.
  *Tests:* `spec/models/project_acceptance_audit_allowance_spec.rb`, `spec/services/partial_closeouts/retry_acceptance_audit_spec.rb`, `spec/jobs/acceptance_audit_retry_job_spec.rb`, `spec/services/issues/request_acceptance_audit_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-058** — When a report-only acceptance-audit response
  is transport-successful but fails JSON or strict assessment validation, Paid
  SHALL reject it before it becomes assessment evidence and MAY make one fresh
  request to each owner-authorized eligible fallback within the existing
  bounded total deadline and per-runner timeout. If all candidates are
  malformed, Paid SHALL retain only bounded provider/model, request/attempt,
  category, timestamp, and rejected field path/expected-type/actual-type
  diagnostics; it SHALL NOT retain model output, prompt content, credentials,
  or unbounded values. Invalid JSON and invalid assessments SHALL use the
  existing bounded report-only retry policy and record successor lineage, while
  a valid unmet or unknown assessment remains substantive and SHALL NOT retry.
  This recovery SHALL preserve runner authorization, credentials, privacy,
  budgets, isolation, and report-only admission and SHALL NOT authorize repair
  or implementation work.
  Authorized run detail and `get_agent_run` SHALL expose the same bounded,
  allowlisted diagnostic projection, omit arbitrary payloads, and tolerate
  malformed historical values. HTML SHALL escape diagnostic text and keep
  request/attempt identifiers in a disclosure. Reading diagnostics SHALL NOT
  contact providers or initiate recovery.
  Pre-publication source assessment and legacy reconciliation SHALL persist
  that same bounded diagnostic projection without changing their existing
  failure categories, Temporal details, retry gates, gap state or source
  disposition. Unavailable diagnostics SHALL NOT become acceptance evidence.
  *Code:* `app/services/llm/request.rb`,
  `app/services/llm/analyze_partial_closeout.rb`,
  `app/temporal/activities/run_acceptance_audit_activity.rb`,
  `app/temporal/activities/reconcile_partial_closeout_activity.rb`,
  `app/temporal/activities/assess_source_closure_activity.rb`,
  `app/services/partial_closeouts/reconcile_legacy.rb`,
  `app/services/partial_closeouts/acceptance_audit_failure.rb`,
  `app/views/agent_runs/_assessment_diagnostics.html.erb`,
  `app/mcp/tools/get_agent_run.rb`.
  *Test:* `spec/services/llm/request_spec.rb`,
  `spec/services/llm/analyze_partial_closeout_spec.rb`,
  `spec/temporal/activities/run_acceptance_audit_activity_spec.rb`,
  `spec/services/partial_closeouts/acceptance_audit_failure_spec.rb`,
  `spec/temporal/activities/reconcile_partial_closeout_activity_spec.rb`,
  `spec/temporal/activities/assess_source_closure_activity_spec.rb`,
  `spec/services/partial_closeouts/reconcile_legacy_spec.rb`,
  `spec/requests/projects/acceptance_audit_diagnostics_spec.rb`,
  `spec/mcp/tools/get_agent_run_audit_diagnostics_spec.rb`,
  `spec/system/acceptance_audit_diagnostics_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-059** — When a report-only acceptance request exhausts
  its routed candidates or raises, Paid SHALL persist the bounded actual route
  trace from `Llm::Request` with its final diagnostic. The trace SHALL identify
  the selected producing attempt rather than infer provider/model from the
  configured primary runner, preserve the existing authentication/configuration
  precedence and substantive-verdict behavior, and mark non-executed candidates
  as `skipped`. Existing safe reconciliation and diagnostic projections SHALL
  allowlist the trace and tolerate rows recorded before it existed.
  *Code:* `app/services/llm/request.rb`,
  `app/services/llm/analyze_partial_closeout.rb`,
  `app/services/partial_closeouts/acceptance_audit_failure.rb`.
  *Test:* `spec/services/llm/request_spec.rb`,
  `spec/services/llm/analyze_partial_closeout_spec.rb`,
  `spec/services/partial_closeouts/acceptance_audit_failure_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-057** — When Paid builds the criterion-level
  acceptance-audit packet and source revision for an issue, it SHALL include
  each matching terminal `closeout_verification` record — keyed by issue,
  criterion, source PR, target SHA, and recipe version — bounded and labeled
  with its run provenance, bounded command/result evidence, outcome,
  current/stale status, and recorded time. Missing authoritative targets,
  mismatched criterion/scope, and changed or unavailable underlying recipes
  SHALL make the result stale. Omitted or truncated verification input SHALL
  mark audit coverage incomplete, and omitted records SHALL still affect the
  source revision. The packet SHALL retain every current distinct criterion
  receipt up to the bounded current-criterion page capacity, independently of
  its bounded stale-history capacity; current criteria SHALL NOT be displaced
  by historical retries. If current criteria exceed that capacity, the packet
  SHALL name a bounded prefix of omitted current criteria and digest them, defer audit
  admission with a resumable incomplete-evidence reason, and never infer
  success from the omission. Complete native stdout and stderr up to 20,000
  bytes each SHALL pass through unchanged within the bounded current and
  history capacities; the independent
  trusted-measurement result bound SHALL remain 2,000 bytes. Capture SHALL
  explicitly record output clipping before a UTF-8-safe byte cut, and the
  packet SHALL preserve that incomplete status even when retained output is
  shorter than its bound. Historical streams without capture metadata that
  reach the capture bound SHALL remain conservatively incomplete (#5238). Evidence SHALL expire at the host-recorded completion time
  plus the reviewed freshness period; a missing or future completion time SHALL leave it
  stale. The packet SHALL expose the expiry, and expiration SHALL change the
  source revision so a cached verdict cannot authorize closure.
  Superseded terminal outcomes SHALL remain visible within
  the bound, marked stale, or be explicitly accounted for as bounded omissions;
  a later success SHALL NOT silently erase an earlier failure. It SHALL mark a
  record stale, without excluding it, when the issue's approved intent, the
  pinned mapping's recipe version/digest, the source PR's authoritative merge
  target, or its declared environment class has since changed; a failed,
  unavailable, cancelled, or truncated record SHALL remain visible without
  being represented as satisfied — satisfaction remains a semantic judgment
  made only through `agent_harness`. The included evidence SHALL change the
  audit's source revision so a prior verdict is not reused. When a newly
  terminal, current `closeout_verification` result is recorded, Paid SHALL
  request at most one report-only acceptance audit for that issue through the
  existing bounded `PartialCloseouts::AutoAudit` retry/admission path,
  scheduled outside the verification run's lock so a scheduling failure
  cannot roll back its terminal status; a cancelled or stale-claim outcome
  SHALL NOT schedule an audit, and this path SHALL NOT create or continue a
  `create_pr` run.
  *Code:* `app/services/llm/analyze_partial_closeout.rb`,
  `app/services/closeout_verifications/evidence.rb`,
  `app/services/partial_closeouts/audit_evidence.rb`,
  `app/services/partial_closeouts/assessment.rb`,
  `app/services/closeout_verifications/execute.rb`,
  `app/models/staged_closeout_mapping.rb`.
  *Test:* `spec/services/closeout_verifications/evidence_spec.rb`,
  `spec/services/partial_closeouts/audit_evidence_spec.rb`,
  `spec/services/partial_closeouts/assessment_spec.rb`,
  `spec/services/closeout_verifications/execute_spec.rb`.

- [ ] **PARTIAL-CLOSEOUT-052** — When a current closeout criterion has a
  reviewed staged-verification mapping, Paid SHALL create only one synthetic,
  report-only `closeout_verification` AgentRun goal for its selected
  `pre_merge`, `merged_revision`, or `live_environment` stage and the
  mapping's resolved RDR-077 phase and phase-scoped capability. The run SHALL
  recheck that persisted phase/capability's effective policy and normal scope,
  grant, actor, trust,
  budget, pause, and recipe/check authorization before execution. A merge SHALL
  make only a merged-revision target eligible when that target is GitHub's
  recorded merge, squash, or rebase revision for the source PR, or an
  authoritatively verified descendant containing its reviewed head. An
  ambiguous association SHALL be `unknown`. A merge SHALL NOT be treated as a
  deployment or live-environment signal.
  *Planned test:* goal/stage authorization and target-availability service
  coverage.

- [ ] **PARTIAL-CLOSEOUT-053** — Paid SHALL accept a staged closeout
  verification mapping only when an authorized maintainer has reviewed a
  versioned, inspectable record binding one stable issue criterion to its stage,
  resolved RDR-077 phase and phase-scoped capability, permitted target shape,
  recipe/check key, immutable version and digest, environment class where
  applicable, freshness policy, and bounded retry policy. A
  `pre_merge` mapping SHALL resolve Coding; a `merged_revision` mapping SHALL
  resolve Release & Deployment; and a `live_environment` mapping SHALL select
  exactly one of Release & Deployment or Operations. Paid SHALL reject every
  other stage/phase pairing before review or dispatch. Dispatch SHALL resolve
  only that persisted reviewed entry
  through the
  existing isolated `TechnicalPrerequisites` recipe or
  `TrustedMeasurements::ALLOWLIST` check path. Untrusted issue or PR prose,
  comments, agent output, and live-signal payloads SHALL NOT select a command,
  recipe/check, stage, phase, capability, target, or closure disposition.
  *Planned test:* mapping validation and untrusted-input rejection service
  coverage.

- [ ] **PARTIAL-CLOSEOUT-054** — For every staged closeout verification
  attempt, Paid SHALL retain the issue, criterion, source PR and reviewed-head
  SHA, selected stage, resolved RDR-077 phase and phase-scoped capability,
  target SHA or live-signal identity, and, for a merged revision, the
  authoritative source-PR-to-target association; recipe/check key/version/digest,
  account/project and environment identity, executor provenance, observation
  time, and bounded/redacted output or artifact
  references with exactly one
  terminal result of `pass`, `fail`, or `unknown`. Missing, ambiguous,
  superseded, or nonmatching targets; unavailable environments; inconclusive
  output; rejected evidence; and expired evidence SHALL remain `unknown` and
  leave the criterion unverified. A change to intent or criterion revision,
  recipe/check mapping or version, phase or capability, source PR, reviewed
  head, target or its association, environment, live signal, or freshness
  period SHALL stale the
  evidence; prior evidence remains inspectable but cannot satisfy the
  criterion.
  *Planned test:* evidence-provenance, freshness, and invalidation service
  coverage.

- [ ] **PARTIAL-CLOSEOUT-055** — Paid SHALL retry a staged closeout
  verification attempt only within the reviewed mapping's bounded retry policy,
  after rechecking current target identity and the persisted RDR-077
  phase/capability's authorization at queue and claim time. A changed target or
  mapping SHALL create a new attempt lineage;
  a terminal `fail` or `unknown` result SHALL NOT be retried or represented
  as a pass. Terminal staged evidence SHALL enter only the existing
  criterion-level assessment and acceptance-audit path. A criterion requiring
  `merged_revision` or `live_environment` evidence SHALL keep #4787's premerge
  source-closure disposition at `Tracks`; any later issue closure SHALL still
  require the existing acceptance decision and delegated-policy gates.
  *Planned test:* bounded retry and source-closure-disposition integration
  coverage.

- [x] **PARTIAL-CLOSEOUT-050** — When an acceptance assessment identifies a
  human authorization or setup prerequisite for an isolated technical check,
  Paid SHALL represent the authorization as an attributed human prerequisite
  and the check as a separate technical criterion joined only by a stable
  authorization identity. The human prerequisite SHALL remain in the human
  Inbox until its submitted evidence is independently validated; the technical
  criterion SHALL use only the existing reviewed-recipe validation action and
  SHALL refuse execution until that authorization is current. Technical
  completion, failure, unavailability, or stale evidence SHALL remain visible
  with its environment, revision, criterion, and provenance and SHALL never
  satisfy an independent human judgment or infer authorization. Each
  non-cancelled terminal technical result SHALL invalidate the assessment
  evidence generation and offer one deduplicated fresh acceptance audit; an
  unchanged generation SHALL not loop. Tenant-scoped prerequisite evidence and
  the existing `run_agent?`/reviewed-recipe authorization remain required.
  *Code:* `app/services/llm/analyze_partial_closeout.rb`,
  `app/services/technical_prerequisites/authorization.rb`,
  `app/services/technical_prerequisites/inbox_actions.rb`,
  `app/services/technical_prerequisites/start_validation.rb`,
  `app/jobs/technical_prerequisite_validation_job.rb`.
  *Test:* `spec/services/technical_prerequisites/authorization_spec.rb`,
  `spec/services/technical_prerequisites/inbox_actions_spec.rb`,
  `spec/jobs/technical_prerequisite_validation_job_spec.rb`,
  `spec/services/llm/analyze_partial_closeout_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-048** — When an operator opens a current
  `partial_closeout` Inbox detail, the system SHALL present a read-only,
  account-scoped, bounded ranking of actionable root prerequisites by distinct
  current visible queue issues they directly and transitively unlock, with an
  inspectable dependency path, assessment freshness, and a next-action label.
  Shared downstream work SHALL be deduplicated; each path SHALL distinguish a
  necessary blocker from a root whose completion alone makes work runnable.
  Persisted cycles, unresolved external edges, and human-decision prerequisites
  SHALL be excluded and visibly counted; a closed issue alone SHALL never be
  represented as acceptance evidence. Rendering SHALL use persisted local
  graph, blocker, eligibility, and assessment state only and SHALL make no
  GitHub or LLM calls or change priorities or dependencies. Graph issue rows SHALL
  preload shared project records separately rather than repeat project audit
  history in each joined issue row. Recursive traversal SHALL bind
  blocking-edge joins to the discovered frontier using the indexed
  dependent-issue lookup, stop after the graph node limit, and terminate cycles
  without materializing an account-wide blocking-edge relation.
  *Code:* `app/services/issues/root_prerequisite_ranking.rb`,
  `app/controllers/inbox_controller.rb`,
  `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`.
  *Test:* `spec/services/issues/root_prerequisite_ranking_spec.rb`,
  `spec/system/partial_closeout_layout_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-044** — When source-closure assessment transport,
  including an unsuccessful runner response, exhausts its bounded, backoff
  retry policy after a branch push, Paid SHALL
  retain the same AgentRun in `waiting_recovery` with the failed step, pushed
  branch and commit, attempt count, sanitized category, and next retry time;
  it SHALL retain the issue/PR work slot, release its idle execution environment,
  and SHALL NOT mark the coding result terminally failed solely for that
  transport outage. New source-closure activity commands SHALL allow 420 seconds
  for the primary within a 480-second shared request budget, a 540-second activity
  deadline, and a 1,800-second schedule deadline for three attempts. Replay SHALL
  retain pre-patch inputs and deadlines. A typed activity timeout SHALL remain recoverable when
  its retry state is either `TIMEOUT` or `MAXIMUM_ATTEMPTS_REACHED`; replay of
  executions predating the timeout-cause patch SHALL retain their recorded path.
  New histories SHALL publish that parking state through the existing bounded
  Temporal control capacity; a finite publication failure is not proof that it
  executed and SHALL not create a PR, completion, assessment, authority, or
  fresh recovery budget. Legacy histories retain their recorded activity
  command and queue.
  *Code:* `app/services/partial_closeouts/source_closure_recovery.rb`,
  `app/temporal/activities/assess_source_closure_activity.rb`,
  `app/temporal/workflows/agent_execution_workflow.rb`,
  `app/temporal/workflows/source_closure_recovery_workflow.rb`.
  *Test:* `spec/services/partial_closeouts/source_closure_recovery_spec.rb`,
  `spec/temporal/activities/assess_source_closure_activity_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_spec.rb`,
  `spec/temporal/workflows/source_closure_recovery_workflow_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-045** — When a waiting source-closure recovery is due
  or authorized by an operator, Paid SHALL claim it once, restore only the
  isolated assessment environment as needed, reassess before PR publication,
  and reuse the same AgentRun and pushed branch. Cancellation and concurrent or
  replayed claims SHALL not rerun coding or duplicate PR publication. A claim
  SHALL remain outside fresh Auto-Pick implementation retry admission once the
  run has recorded that pushed revision or other implementation work. A claim
  that outlives its bounded lease SHALL be reclaimable only after the prior
  execution terminates or is authoritatively absent. Lease expiry or
  an ambiguous start response SHALL require a bounded authoritative status
  check before another claim. Unavailable status SHALL defer recovery without
  clearing the prior claim or starting a successor. A claim SHALL be rejected
  if ownership changed since its status check. Successful recovery
  SHALL run the same best-effort screenshot, decision-record, and applicable
  LID-planning post-publication steps as the primary workflow. A branch mismatch
  SHALL remain visibly parked without scheduling
  automatic retries or provisioning additional assessment environments.
  Authorized chat/MCP clients SHALL inspect bounded recovery diagnostics through
  `get_agent_run` and request the same recovery job through confirmed
  `retry_source_closure`. The tool SHALL reject foreign-tenant, unauthorized,
  non-waiting, and unconfirmed requests without creating a replacement run;
  enqueue refusal SHALL be reported rather than claimed as queued.
  *Code:* `app/jobs/source_closure_recovery_job.rb`,
  `app/temporal/workflows/source_closure_recovery_workflow.rb`,
  `app/controllers/projects/agent_runs_controller.rb`.
  *Tool:* `app/mcp/tools/retry_source_closure.rb`,
  `app/mcp/tools/get_agent_run.rb`.
  *Test:* `spec/services/partial_closeouts/source_closure_recovery_spec.rb`,
  `spec/jobs/source_closure_recovery_job_spec.rb`,
  `spec/jobs/source_closure_recovery_job_ownership_spec.rb`,
  `spec/requests/projects/source_closure_recovery_spec.rb`,
  `spec/temporal/workflows/source_closure_recovery_workflow_spec.rb`.
  *Tool test:* `spec/mcp/tools/retry_source_closure_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-073** — When the revision-bound source-closure PR
  publication guard rejects a recovery, Paid SHALL retain bounded expected and
  observed head identities and classify the comparison as `verified`, `moved`,
  `missing`, or `unavailable`. A missing ref SHALL remain distinct from a moved
  ref, and a GitHub or transport failure SHALL be retained as an `unavailable`
  comparison and SHALL raise through normal retry handling rather than being
  represented as either drift or success. The
  original run, branch, result commit, assessment and recovery counters SHALL
  remain authoritative. A confirmed authorized recovery MAY bind a `moved`
  observation as its publication revision under the locked claim, SHALL record
  that disposition without replacing the original result commit, and SHALL
  reassess that selected revision before applying the expected-head publication
  guard again. A reassessment SHALL refuse an assessment snapshot decided for
  another revision and SHALL bind its result to the selected revision. A
  duplicate recovery SHALL NOT replace the claimed revision;
  concurrent movement SHALL park with its new observation. Missing and
  unavailable revisions SHALL NOT be selected, and an automatic claim SHALL NOT
  select one. The run Inbox and authorized
  run-inspection tool SHALL
  expose the recorded comparison so a later authorized reconciliation can make
  a revision-bound continuation or supersession decision without inferring
  equivalence from commit messages or prior agent prose.
  *Code:* `app/temporal/activities/create_pull_request_activity.rb`,
  `app/temporal/workflows/source_closure_recovery_workflow.rb`,
  `app/temporal/activities/assess_source_closure_activity.rb`,
  `app/services/partial_closeouts/assessment.rb`,
  `app/services/partial_closeouts/source_closure_recovery.rb`,
  `app/jobs/source_closure_recovery_job.rb`,
  `app/mcp/tools/get_agent_run.rb`.
  *Test:* `spec/temporal/activities/create_pull_request_activity_spec.rb`,
  `spec/temporal/workflows/source_closure_recovery_workflow_spec.rb`,
  `spec/temporal/activities/assess_source_closure_activity_spec.rb`,
  `spec/services/partial_closeouts/source_closure_recovery_spec.rb`,
  `spec/jobs/source_closure_recovery_job_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-066** — When an authorized operator requests
  source-closure recovery, Paid SHALL inspect the original waiting run's
  current recovery ownership, finite operator allowance, and current admission
  guards before queueing, and SHALL evaluate that disposition without the cost
  guard's period rollover or threshold-alert bookkeeping. A request blocked by
  an unchanged exhausted allowance or current admission denial SHALL retain
  the original run, SHALL record the refusal as the run's visible stop reason
  unless the run stopped waiting or a current claim owns the recovery, SHALL
  enqueue neither recovery nor coding work, and SHALL report the actionable
  disposition. A queued request SHALL remain explicitly distinct from
  admission or execution, and the job SHALL recheck the same guards under its
  locked claim because they may change after queueing.
  *Code:* `app/services/partial_closeouts/source_closure_recovery.rb`,
  `app/services/partial_closeouts/source_closure_recovery_admission.rb`,
  `app/services/partial_closeouts/request_source_closure_recovery.rb`,
  `app/services/cost_budgets/check.rb`,
  `app/controllers/projects/agent_runs_controller.rb`,
  `app/mcp/tools/retry_source_closure.rb`, `app/mcp/tools/get_agent_run.rb`.
  *Test:* `spec/services/partial_closeouts/request_source_closure_recovery_spec.rb`,
  `spec/requests/projects/source_closure_recovery_spec.rb`,
  `spec/mcp/tools/retry_source_closure_spec.rb`,
  `spec/services/cost_budgets/check_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-061** — When recoverable source-closure assessment
  failures re-park the same original run, pushed commit, failed step, and
  lineage across workflow epochs or process restarts, Paid SHALL admit no more
  than the current project automatic source-closure recovery limit (five by
  default) in recovery claims, including the legacy
  `recovery_attempt` claim history recorded before the automatic counter was
  introduced; once the dedicated automatic counter is present, operator claims
  SHALL NOT consume automatic capacity. It SHALL preserve prior claim history,
  failure category, branch, and commit, retain a visible
  `automatic_recovery_budget_exhausted` stop, and schedule no successor after
  exhaustion. Assessment request provenance and actual request count SHALL be
  retained separately from claim counts. Delayed duplicate jobs, stale leases,
  and unavailable ownership RPCs retain the existing ownership guard and SHALL
  not mint a claim or an assessment environment. At every locked claim
  boundary, Paid SHALL recheck current automatic-phase authorization, source
  issue trust, project and issue pause state, and project cost budget through
  the existing policy and budget contracts. A denial SHALL retain the original
  run, branch, commit and counters, make its actionable reason visible, and
  start neither an environment nor an assessment request. Each recovery
  workflow SHALL have a finite total execution deadline, and its assessment
  activity SHALL have a shorter finite schedule-to-close deadline covering
  queue delay and retries; expiry SHALL return through the ordinary parked
  recovery and cleanup path without replacing the original record or renewing
  exhausted capacity.
  The sweep SHALL reconcile a bounded batch of expired claims, using elapsed
  time across UTC offsets and advancing past live claims. Only a confirmed
  Temporal timeout for the same recovery attempt and claim timestamp SHALL
  release ownership. Missing or unavailable status SHALL preserve the claim.
  The periodic reconciliation sweep SHALL schedule a bounded batch of
  unscheduled, unclaimed recoveries for recoverable assessment failures when
  the current limit permits another claim and automatic admission is open.
  It SHALL reconsider prior automatic allowance and admission denials,
  preserve terminal stops and consumed claims, and persist the retry marker
  with the enqueue. A resumed job SHALL claim only the retry marker it was
  queued for and release that marker if it fails before claiming. The existing
  recovery job SHALL retain its ownership and locked admission checks.
  *Code:* `app/services/partial_closeouts/source_closure_recovery.rb`,
  `app/services/partial_closeouts/source_closure_recovery_admission.rb`,
  `app/jobs/source_closure_recovery_job.rb`,
  `app/temporal/activities/park_source_closure_recovery_activity.rb`,
  `app/temporal/activities/assess_source_closure_activity.rb`,
  `app/temporal/workflows/source_closure_recovery_workflow.rb`.
  *Test:* `spec/services/partial_closeouts/source_closure_recovery_spec.rb`,
  `spec/jobs/source_closure_recovery_job_spec.rb`,
  `spec/jobs/source_closure_recovery_job_ownership_spec.rb`,
  `spec/temporal/workflows/source_closure_recovery_workflow_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-060** — When an authorized operator explicitly
  requests source-closure recovery through the existing run-detail or confirmed
  MCP boundary, Paid SHALL consume separately recorded operator
  recovery claims up to the current project operator limit (five by default) without resetting automatic claims or creating a replacement
  run. The locked claim SHALL recheck the requesting operator's current run
  permission without requiring automatic picking, and SHALL retain current
  source-trust, pause, and hard-cost-budget guards. A denied request SHALL not
  consume either claim counter. Operator allowance exhaustion SHALL remain
  visible as `operator_recovery_budget_exhausted`. Both limits SHALL be
  independently configurable as nullable positive integers through project
  settings and authorized agent tools. Claim admission, scheduling and remaining
  allowance projections SHALL use current persisted values. Raising a limit
  SHALL preserve consumed claims; lowering it SHALL not revoke an active claim.
  Changing a limit SHALL leave dispatch to the periodic sweep and SHALL not
  bypass trust, pause, ownership or cost-budget guards. Status SHALL preserve branch/head mismatch
  guidance after a limit increase and SHALL report a concurrent admission denial
  without raising or authorizing recovery from stale displayed allowance.
  Cost-budget denial SHALL remain distinguishable from claim-count exhaustion.
  Inbox guidance SHALL use current run state and request-scoped project limits
  without per-notification settings queries, mutating notification history,
  resolving notifications or dispatching recovery.
  The recovery SHALL remain assessment-only and retain the original commit, branch, failure evidence,
  and publication checks. When an operator recovery parks after a recoverable
  assessment failure, the independently-budgeted automatic retry chain SHALL
  remain scheduled while automatic capacity remains; `next_retry_at` SHALL be
  nil whenever no automatic retry is scheduled.
  *Code:* `app/mcp/tools/retry_source_closure.rb`,
  `app/controllers/projects/agent_runs_controller.rb`,
  `app/jobs/source_closure_recovery_job.rb`,
  `app/services/partial_closeouts/source_closure_recovery.rb`,
  `app/services/partial_closeouts/source_closure_recovery_admission.rb`,
  `app/temporal/workflows/source_closure_recovery_workflow.rb`.
  *Test:* `spec/mcp/tools/retry_source_closure_spec.rb`,
  `spec/requests/projects/source_closure_recovery_spec.rb`,
  `spec/services/partial_closeouts/source_closure_recovery_spec.rb`,
  `spec/temporal/workflows/source_closure_recovery_workflow_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-065** — When an authorized operator's waiting
  source-closure recovery request is accepted through either the run-detail or
  confirmed MCP boundary, Paid SHALL persist an account-scoped
  `agent_run.source_closure_recovery_requested` audit event through the
  existing audit recorder. The event SHALL identify the actor and original
  AgentRun and retain the pinned branch, result/source commit identity,
  requested phase, boundary, and queued job provenance; it SHALL NOT represent
  an execution or claim. Paid SHALL serialize the waiting-state check and request
  acceptance against transitions of the original AgentRun.
  An enqueue refusal, unconfirmed request, authorization
  denial, tenant denial, or non-waiting run SHALL create no accepted-request
  event. If queueing succeeds but audit persistence fails, Paid SHALL report
  the queued-but-unaudited partial outcome without retrying the job or
  misrepresenting a recovery execution.
  *Code:* `app/services/partial_closeouts/request_source_closure_recovery.rb`,
  `app/controllers/projects/agent_runs_controller.rb`,
  `app/mcp/tools/retry_source_closure.rb`, `app/models/account_activity_event.rb`.
  *Test:* `spec/services/partial_closeouts/request_source_closure_recovery_spec.rb`,
  `spec/services/partial_closeouts/request_source_closure_recovery_call_spec.rb`,
  `spec/requests/projects/source_closure_recovery_spec.rb`.
  *Tool test:* `spec/mcp/tools/retry_source_closure_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-072** — When a source-closure recovery record is
  rendered or inspected, Paid SHALL distinguish a scheduled automatic retry,
  a lease-current claim, a blocked or exhausted record, a branch/head mismatch,
  an unscheduled legacy record, an authoritatively completed run lifecycle, and
  an inactive run that ended without completing recovery. An expired claim
  SHALL remain historical metadata and SHALL NOT hide current operator
  admission. A missing `next_retry_at` or `stop_reason` SHALL NOT prove
  completion. The web detail and `get_agent_run` SHALL show preserved-work status, automatic and
  operator allowance remaining, whether automation will retry, and only the
  currently supported next action. A confirmed retry request SHALL recheck
  current admission before queueing, SHALL refuse a spent allowance or active
  claim with actionable guidance, and SHALL state that an accepted queue request
  is not an admission or completed recovery.
  *Code:* `app/services/partial_closeouts/source_closure_recovery_status.rb`,
  `app/services/partial_closeouts/request_source_closure_recovery.rb`,
  `app/views/agent_runs/_detail.html.erb`, `app/mcp/tools/get_agent_run.rb`.
  *Test:* `spec/services/partial_closeouts/source_closure_recovery_status_spec.rb`,
  `spec/services/partial_closeouts/request_source_closure_recovery_spec.rb`,
  `spec/requests/projects/source_closure_recovery_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-031** — When Paid assesses closeout for an agent
  run, it SHALL use that run's effective configured runner, policy-permitted
  tier model, and configured credentials through `agent_harness`,
  without requiring a particular provider or consulting unrelated host API
  keys. It SHALL reuse an existing isolated environment; report-only host
  calls SHALL use the runner's explicit API credential or native subscription
  with conflicting API variables unset. Managed subscription credentials
  without an isolated environment and missing or disabled configuration SHALL
  fail explicitly rather than select an implicit provider.
  *Code:* `app/services/llm/request.rb`,
  `app/services/llm/analyze_partial_closeout.rb`.
  *Test:* `spec/services/llm/analyze_partial_closeout_spec.rb`,
  `spec/services/llm/request_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-030** — When Paid requests a partial-closeout
  assessment, it SHALL supply the JSON response contract to CLI subscription
  callers, identify unsuccessful transport responses using safe
  status metadata without provider payloads or credentials, and classify
  harness authentication exceptions into bounded retry diagnostics. Transport
  failure SHALL remain a failure rather than acceptance evidence.
  *Code:* `app/services/llm/analyze_partial_closeout.rb`.
  *Test:* `spec/services/llm/analyze_partial_closeout_spec.rb`,
  `spec/services/issues/closeout_evidence_spec.rb`,
  `spec/services/issues/resolve_closeout_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-034** — When a partial-closeout request cannot obtain
  a valid assessment from the run's configured runner, it SHALL remain
  fail-closed and persist a bounded failure category, actual provider/model
  provenance when available, request and attempt identities, and structural
  invalid-field paths/types where applicable; it SHALL not persist response
  content or credentials. Authentication failures SHALL state the configured
  credential recovery action rather than being reported as a generic malformed
  assessment.
  *Code:* `app/services/llm/analyze_partial_closeout.rb`,
  `app/temporal/activities/reconcile_partial_closeout_activity.rb`.
  *Test:* `spec/services/llm/analyze_partial_closeout_spec.rb`,
  `spec/temporal/activities/reconcile_partial_closeout_activity_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-032** — When an authorized technical-prerequisite
      validation is prepared from a partial-closeout item, the system SHALL
      pin a native check to the source run's produced revision when available,
      using its base revision only when no produced revision exists; SHALL
      inspect compatible execution hosts through the existing backend scheduler
      rather than infer availability from the operator workspace; SHALL refuse
      unchanged retries by recording an exact setup or scoped-rollout approval
      action when no compatible host or required `marketplace_tool_sidecars`
      authorization exists; and, when runnable, SHALL execute only the reviewed
      analyzer recipe command through the isolated AgentRun environment on the
      inspected host, SHALL provision explicitly configured project services
      through the selected runner before container startup and use its private
      per-run database/environment, SHALL release those resources after stopping
      execution on success, failure, cancellation or deleted-run cleanup while
      preserving other runs/previews and excluding credentials from evidence
      (#5219), SHALL restore the pinned commit into the shallow clone
      before executing it, SHALL retain bounded stdout, stderr, exit status,
      pinned checkout/image/tool identity, sidecar endpoint, and cleanup
      evidence, and SHALL report `unavailable`, `failed`, or `completed`
      without exposing host shell or Docker-socket access. Each terminal
      record SHALL update the originating run's bounded reconciliation evidence
      and invalidate the closeout assessment source revision so a subsequent
      bounded assessment uses the collected record. The validation run
      SHALL be report-only: it SHALL NOT inherit the implementation-admission
      gate of an implementation goal, and it SHALL NOT start an LLM agent
      execution workflow. When an operator cancels a running validation,
      execution SHALL stop cooperatively before the next provisioning or
      command boundary and SHALL clean up any environment already provisioned.
      When the partial-closeout Inbox pane has a validation record, it SHALL
      render the latest outcome and its exact setup action. For each unmet or
      unknown criterion that the current closeout assessment classifies as
      requiring technical validation, the
      Inbox SHALL present one named, reviewed-recipe action when its selected
      requirement, pinned source run, and exact required tool attachment are ready;
      otherwise it SHALL state the specific setup action. It SHALL not show a
      generic recipe picker or present unrelated project checks as acceptance
      validation. A stale assessment SHALL require a fresh audit before any
      criterion-specific validation action is offered.
      *Code:* `app/services/technical_prerequisites/capability_inspection.rb`,
      `app/services/technical_prerequisites/inbox_actions.rb`,
      `app/services/llm/analyze_partial_closeout.rb`,
      `app/services/technical_prerequisites/start_validation.rb`,
      `app/services/technical_prerequisites/validate_execution.rb`,
      `app/services/containers/service_provisioner.rb`,
      `app/services/execution_runners/local_docker_runner.rb`,
      `app/jobs/technical_prerequisite_validation_job.rb`,
      `app/controllers/projects/agent_runs_controller.rb`,
      `app/models/agent_run.rb`,
      `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`.
      *Test:* `spec/services/technical_prerequisites/validate_execution_spec.rb`,
      `spec/services/containers/service_provisioner_spec.rb`,
      `spec/services/execution_runners/local_docker_runner_spec.rb`,
      `spec/services/technical_prerequisites/start_validation_spec.rb`,
      `spec/jobs/technical_prerequisite_validation_job_spec.rb`,
      `spec/requests/projects/technical_prerequisite_validations_spec.rb`,
      `spec/services/llm/analyze_partial_closeout_spec.rb`,
      `spec/requests/inbox_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-029** — When Paid publishes or repairs a source-issue
  pull-request body, it SHALL use a persisted source-closure disposition derived
  from the current criterion-level partial-closeout assessment and its
  source-evidence and intent revisions. It SHALL publish a closing reference
  only when every assessed criterion is satisfied and no gaps remain; unmet,
  blocked, report-only, stale, malformed, or absent assessments SHALL publish a
  non-closing tracking reference. The semantic assessment SHALL use
  `agent_harness`; deterministic code SHALL validate revision freshness and
  publish the resulting disposition without granting authority to PR prose.
  *Code:* `app/services/partial_closeouts/source_closure_disposition.rb`,
  `app/services/pull_requests/source_closure_body.rb`,
  `app/temporal/activities/assess_source_closure_activity.rb`.
  *Test:* `spec/services/partial_closeouts/source_closure_disposition_spec.rb`,
  `spec/services/pull_requests/source_closure_body_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-050** — When Paid is about to automatically merge an
  open Paid-generated source PR, it SHALL re-publish that PR's source-issue
  reference from a disposition bound to the fetched PR head, current source
  intent revision, and cited criterion-level evidence. It SHALL publish
  `Closes` only when every criterion is satisfied with cited evidence and the
  current merge gates pass; a changed head, intent, verification result,
  missing or most-recently failed assessment, or failed publication SHALL
  retain or restore `Tracks` before merge. The re-publication SHALL be
  idempotent, preserve unrelated PR body content and references, and SHALL NOT
  edit a closed or merged PR.
  *Code:* `app/services/pull_requests/refresh_source_closure.rb`,
  `app/services/pull_requests/source_closure_body.rb`,
  `app/temporal/activities/merge_pull_request_activity.rb`.
  *Test:* `spec/services/pull_requests/refresh_source_closure_spec.rb`,
  `spec/services/pull_requests/source_closure_body_spec.rb`,
  `spec/temporal/activities/merge_pull_request_activity_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-025** — When the daily legacy partial-closeout
  reconciliation sweep runs, the system SHALL invoke `ReconcileLegacy` once
  for each active account using the persisted account/run cursor in its chained
  GoodJob arguments, record the bounded batch outcome and cursor, and resume
  the next window until the account backlog is exhausted. A scheduled
  invocation arriving during a batch SHALL leave a queued admission slot for
  that cursor-carrying continuation. Advisory-lock contention SHALL not
  enqueue a duplicate. The scheduler SHALL not mutate `paid_state` or bypass
  continuation admission, and its log plus the reconciled run's existing Inbox
  assessment SHALL expose the outcome to operators.
  *Code:* `app/jobs/legacy_partial_closeout_reconciliation_sweep_job.rb`,
  `app/services/partial_closeouts/reconcile_legacy.rb`.
  *Test:* `spec/jobs/legacy_partial_closeout_reconciliation_sweep_job_spec.rb`,
  `spec/config/good_job_configuration_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-024** — When a current, bounded partial-closeout
  assessment finds no remaining gap after previously recorded work has shipped,
  the system SHALL automatically authorize and queue exactly one fresh acceptance
  audit through the existing scoped continuation path when the project’s normal
  auto-pick gate and all continuation admission guards permit it. The run SHALL be
  automatic and retain the normal evidence digest, budget, trust, pause,
  dependency, scanner-verification, and dequeue rechecks; an explicit hold or
  disabled automation SHALL not be bypassed. When agent-owned work remains, the
  system SHALL create or reuse its focused owners and wait; human prerequisites
  SHALL remain specific Inbox requests while independent owners can progress.
  Replays and concurrent workers SHALL reuse the existing continuation request and
  run rather than create duplicates.
  *Code:* `app/services/partial_closeouts/advance.rb`,
  `app/services/partial_closeouts/reconcile_legacy.rb`,
  `app/temporal/activities/reconcile_partial_closeout_activity.rb`,
  `app/temporal/activities/advance_partial_closeout_activity.rb`,
  `app/temporal/workflows/agent_execution_workflow.rb`,
  `app/services/issues/request_continuation.rb`.
  *Test:* `spec/services/partial_closeouts/advance_spec.rb`,
  `spec/temporal/activities/advance_partial_closeout_activity_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-023** — When a partial-closeout Inbox pane or its
  authorized chat context renders, the system SHALL expose the persisted
  criterion-level assessment with satisfied, unmet, or unknown states, cited
  evidence, current owner state, and human/external prerequisites. It SHALL
  show the assessment's source-evidence revision, approved-intent revision,
  age, classification, and next action. A change to either revision SHALL mark
  the assessment stale without treating a closed child or absent evidence as
  completion. Rendering SHALL reuse the persisted assessment and deterministic
  current evidence checks; a fresh semantic assessment is an explicit bounded
  agent-harness operation, not a per-render LLM call.
  *Code:* `app/services/partial_closeouts/assessment.rb`,
  `app/services/llm/analyze_partial_closeout.rb`,
  `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`,
  `app/services/inbox/chat_context.rb`.
  *Test:* `spec/services/partial_closeouts/assessment_spec.rb`,
  `spec/requests/inbox_spec.rb`, `spec/services/inbox/chat_context_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-027** — When an authorized operator requests a
  missing or stale acceptance assessment, the system SHALL queue one bounded,
  report-only acceptance audit through the existing continuation admission
  path. The persisted request SHALL identify the audit mode and the resulting
  run SHALL refresh the criterion assessment without creating implementation
  work, a pull request, a follow-up run, or an issue-state transition. Normal
  evidence-generation deduplication, cancellation, failure, retry, budget,
  trust, pause, dependency, and approved-design guards SHALL remain in effect,
  and deduplication SHALL only reuse an open request whose persisted mode and
  run goal match the requested operation; a conflicting open mode SHALL be
  refused so audit and implementation authorizations remain distinct.
  *Code:* `app/services/issues/request_acceptance_audit.rb`,
  `app/services/issues/request_continuation.rb`,
  `app/temporal/activities/run_acceptance_audit_activity.rb`,
  `app/temporal/workflows/agent_execution_workflow.rb`.
  *Test:* `spec/services/issues/request_acceptance_audit_spec.rb`,
  `spec/temporal/activities/run_acceptance_audit_activity_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-051** — When a partial closeout's assessment is
  missing or stale and its own active prerequisite notification requires only
  human evidence, Paid SHALL admit one authorized, revision-bound,
  report-only acceptance audit at request time and dequeue time without
  releasing that notification or admitting implementation work. Open-request,
  active-run, tenant, actor, budget, dependency, pause, trust, and all other
  guards SHALL remain authoritative. An external prerequisite, a genuine human
  decision hold, or unchanged current evidence SHALL refuse the audit with its
  supported recovery action. A resulting assessment SHALL not treat environment
  availability as acceptance evidence and SHALL expose only a criterion-specific
  reviewed validation, named setup/authorization requirement, or genuine human
  decision as its next action.
  *Code:* `app/services/issues/request_continuation.rb`,
  `app/services/automation/strategies/auto_pick/default_candidate_source.rb`,
  `app/services/agent_runs/recheck_issue_eligibility.rb`.
  *Test:* `spec/services/issues/request_acceptance_audit_spec.rb`,
  `spec/services/partial_closeouts/auto_audit_spec.rb`,
  `spec/services/agent_runs/recheck_issue_eligibility_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-035** — When a report-only acceptance audit completes,
  the system SHALL pass its persisted criterion assessment through the
  deterministic partial-closeout reconciler before completing the audit run.
  The reconciliation SHALL persist its terminal status and any follow-up owner
  or operator prerequisite evidence, while the audit SHALL leave the source
  issue state unchanged and SHALL not perform a second semantic assessment.
  *Code:* `app/temporal/activities/run_acceptance_audit_activity.rb`,
  `app/services/partial_closeouts/reconcile.rb`.
  *Test:* `spec/temporal/activities/run_acceptance_audit_activity_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-047** — When Paid requests a source-closure
  assessment, including a report-only postmerge acceptance audit, it SHALL
  supply the current source issue's bounded acceptance text and only
  authoritatively linked, repository-qualified merged PR identities and
  bounded descriptions with
  available originating-run summary, commit, and recorded verification
  outcome. It SHALL identify missing, omitted, or truncated evidence and treat
  source, PR, and agent text as untrusted data. It SHALL instruct the assessor
  that merge status or agent claims
  alone do not prove criterion satisfaction. A criterion without sufficient
  current evidence SHALL remain unknown. A change to a linked PR description
  SHALL stale the prior assessment, including a change made while the audit is
  running. When source issue text or a merged PR description is truncated, or
merged PR evidence is omitted, or source issue text or a PR description changes while assembling
  the input, the system SHALL record
  incomplete input coverage, refuse acceptance-based closure, and present a
  concrete evidence-repair action instead of a closure action.
  *Code:* `app/services/llm/analyze_partial_closeout.rb`,
  `app/services/partial_closeouts/audit_evidence.rb`,
  `app/services/partial_closeouts/assessment.rb`,
  `app/services/partial_closeouts/source_closure_disposition.rb`.
  *Test:* `spec/services/llm/analyze_partial_closeout_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-069** — When a trusted merged PR description exceeds
  the former 6,000-character prefix limit, Paid SHALL supply its complete current
  text once within a finite 72,000-character limit while retaining the PR identity,
  body digest, tenant/project scope, and current revision check. If the finite
  description limit is exhausted, the assessment SHALL remain incomplete and
  SHALL name the affected merged PR body and Paid-owned retrieval recovery;
  it SHALL retain the assessor's substantive next action for resumption after
  evidence recovery. Fresh legacy reason-only truncation records SHALL recover
  affected PR identities from the same tenant-bound linked evidence using the
  former limit, without changing the persisted assessment. Incomplete PR evidence
  SHALL not support acceptance or
  closure, reset audit allowances, rerun native checks, or rewrite a prior
  verdict.
  *Code:* `app/services/partial_closeouts/audit_evidence.rb`,
  `app/services/partial_closeouts/assessment.rb`.
  *Test:* `spec/services/partial_closeouts/audit_evidence_spec.rb`,
  `spec/services/partial_closeouts/assessment_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-028** — When a trusted, open non-PR issue has merged
  closeout evidence and is held in `manual_review`, the bounded legacy
  reconciler SHALL perform at most one durable criterion assessment and reuse
  the existing owner/prerequisite reconciliation path to provide a concrete
  recovery owner or human action. It SHALL preserve the manual-review state,
  reason, labels, closure state, normal auto-pick/dequeue guards, and rollout
  controls; it SHALL not treat a merged PR, closed child, or assessment alone
  as acceptance. `needs_input`, pauses, untrusted issues, closed issues, and
  pull requests remain excluded. A terminal reconciliation record SHALL
  suppress repeated no-change assessments.
  *Code:* `app/services/partial_closeouts/reconcile_legacy.rb`.
  *Test:* `spec/services/partial_closeouts/reconcile_legacy_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-001** — When `Issues::CloseoutEvidence` evaluates an
  issue, the system SHALL assemble the closeout evidence set from (a) merged
  PR rows linked to the issue via `parent_issue_id`, (b) merged PR rows matched
  to an originating `create_pr` run's recorded `pull_request_number` through
  the repo-qualified URL join, and (c) `no_code_required_at`, and SHALL derive
  a stable SHA-256 outcome-generation digest over that set using terminal
  timestamps (`agent_runs.completed_at`, falling back to the PR row's
  `created_at`), such that any newly linked merged PR or newly stamped
  no-code declaration produces a different digest.
  *Code:* `app/services/issues/closeout_evidence.rb`.
  *Test:* `spec/services/issues/closeout_evidence_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-002** — When an open, non-pull-request issue carries
  closeout evidence and is not admissible by
  `Automation::Strategies::AutoPick::DefaultCandidateSource.eligible_scope`
  (so an epic that re-armed under `AUTO-PICK-QUEUE-010` is not stalled), and
  the issue holds no explicit operator state (`paused`, an auto-pick skip
  label, a needs-input label, `paid_state` in `needs_input`/`manual_review`,
  `runner_retry_abandoned_at`), has no blocking run and no open continuation
  request, and is not resolved-complete against the current evidence
  generation, the system SHALL expose it as a `partial_closeout` inbox entry
  (same authorized Inbox visibility every lane uses — account isolation plus
  owner visibility, independent of automatic work-selection eligibility,
  `INBOX-FOUNDATION-006`) whose detail shows the source PR/run links, the recorded completion outcome,
  unresolved prerequisites, and the exact reason automatic continuation cannot
  proceed. The entry SHALL clear when the issue closes, when a continuation
  request is opened for it, when it is resolved-complete against the current
  generation, and SHALL reappear only when a new evidence generation exists.
  *Code:* `app/services/inbox/queue.rb`, `app/services/inbox/count.rb`,
  `app/services/issues/closeout_status.rb`,
  `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`.
  *Test:* `spec/services/inbox/queue_spec.rb`, `spec/services/inbox/count_spec.rb`,
  `spec/services/issues/closeout_status_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-042** — When the partial-closeout Inbox lane reads the
  accepted persisted stall projection, the
  system SHALL recompute that projection outside Inbox rendering whenever an
  issue's closeout evidence, blocking runs, continuation request, explicit
  holds, or admission-relevant runner configuration change; SHALL remove a
  projected stall that the live admission scope no longer holds; SHALL keep the
  previous projection when a recomputation fails; SHALL atomically persist a
  project checkpoint for every successful recomputation, including an empty
  result, so an evaluated project with no stalls is distinguishable from an
  unevaluated project; SHALL schedule an initial recomputation when a project
  is enrolled in the projection rollout; SHALL periodically compare each
  enabled project's admission-input fingerprint with its successful checkpoint
  and recompute missing or stale checkpoints so missed triggers self-heal,
  including when a time-bound admission hold expires without a database write;
  SHALL coalesce repeated invalidations so each project has at most one queued
  recomputation in addition to any recomputation already running; and SHALL keep
  `DefaultCandidateSource.eligible_scope` as the final admission authority at
  continuation preflight, at the dequeue recheck, and at run start.
  Each durable input scope SHALL compute its count and latest update in one
  grouped query per batch without changing fingerprints, including empty groups
  and deletion of a row older than the latest update. The
  projection SHALL be tenant-isolated and SHALL never grant a continuation or
  mutate `paid_state`.
  PostgreSQL SHALL isolate both checkpoint and entry reads and writes by the
  owning project's account, and SHALL reject an entry referencing an issue in
  another project, including during intentional system access.
  *Issue:* #4558.
  *RDR:* `docs/rdrs/RDR-081-partial-closeout-lane-read-model.md`.
  *Code:* `Issues::StalledCloseoutProjection`,
  `Issues::PartialCloseoutProjectionInputWatermark`,
  `RecomputePartialCloseoutProjectionJob`,
  `PartialCloseoutProjectionReconciliationSweepJob`, `Inbox::Queue`,
  `Inbox::Count`, `Inbox::Availability`.
  *Test:* `spec/services/issues/partial_closeout_projection_input_watermark_spec.rb`,
  `spec/services/issues/stalled_closeout_projection_spec.rb`,
  `spec/security/partial_closeout_projection_spec.rb`,
  `spec/services/issues/stalled_closeout_projection_invalidation_spec.rb`,
  `spec/jobs/partial_closeout_projection_reconciliation_sweep_job_spec.rb`,
  plus the existing Inbox queue/count/availability coverage.

- [x] **PARTIAL-CLOSEOUT-043** — The partial-closeout lane's list, nav-badge
  count, and filter matrix SHALL
  read one shared projection reader and SHALL report the same lane membership
  for the same operator; for each project with a successful projection
  checkpoint, an Inbox index render SHALL evaluate no
  `DefaultCandidateSource.eligible_scope` on its request path; a project with
  no successful checkpoint SHALL remain on the live path until a recomputation
  succeeds; and an
  operator action taken from a projected lane entry SHALL still be decided by
  the live scoped continuation preflight.
  *Issue:* #4558.
  *RDR:* `docs/rdrs/RDR-081-partial-closeout-lane-read-model.md`.
  *Code:* `Inbox::Queue`, `Inbox::Count`, `Inbox::Availability`,
  `Issues::StalledCloseoutProjection`.
  *Test:* `spec/services/issues/stalled_closeout_projection_spec.rb` and the
  existing Inbox lane consumers.

- [x] **PARTIAL-CLOSEOUT-076** — When the partial-closeout Inbox benchmark
  runs, it SHALL roll back all seeded records, including the account, on
  success or failure. A successful run SHALL print all four scenarios after
  rollback.
  *Code:* `scripts/inbox/measure_partial_closeout_lane.rb`.
  *Test:* `spec/script/inbox_measurement/measure_partial_closeout_lane_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-026** — When the Inbox evaluates multiple
  partial-closeout candidates for one project, it SHALL batch the closeout
  evidence and admission-diagnostic inputs while preserving every candidate's
  blocker messages and rendered entry, so query count does not grow with the
  candidate count.
  *Code:* `app/services/issues/closeout_evidence.rb`,
  `app/services/issues/closeout_status.rb`, `app/services/issues/stalled_closeouts.rb`.
  *Test:* `spec/services/inbox/queue_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-003** — When an authorized user requests a
  continuation for such an issue, the system SHALL persist an
  `IssueContinuationRequest` recording the actor, a required reason, the
  evidence snapshot, and the outcome-generation digest, and SHALL queue at
  most one `create_pr` run for the issue across double-clicks, replay, and
  concurrent requests: the request and its run are created in one transaction,
  a partial unique index allows only one open request per issue, and
  `idx_agent_runs_unique_active_issue` bounds the run itself. When the
  continuation run reaches a terminal status, the system SHALL close the
  request as consumed so the terminal guards re-arm — the issue is
  deliberately continued once per request.
  *Code:* `app/services/issues/request_continuation.rb`,
  `app/models/issue_continuation_request.rb`, `app/models/agent_run.rb`.
  *Test:* `spec/services/issues/request_continuation_spec.rb`,
  `spec/models/issue_continuation_request_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-004** — When a continuation is requested (or
  validated at admission), the system SHALL admit the issue by passing
  `continuation_authorized_issue_ids` to `eligible_scope`, which lifts only
  the merged-PR and no-code guards for exactly those issues; every other
  eligibility rule SHALL still apply — active-run uniqueness, dependencies
  (with unmet prerequisites explained to the user), trust, feature release /
  design revision holds, analysis backoff, tier feasibility, budgets, issue
  and project pauses, skip labels, needs-input, and manual review — and the
  request SHALL be refused with the specific reason when any of them blocks.
  The admission decision SHALL be preflighted with the same scoped
  `eligible_for_dequeue?` evaluation the dequeue recheck applies
  (`CloseoutStatus` residual guard, evaluated from one shared set of project
  inputs per `StalledCloseouts` project batch), so a request can never queue a run that dequeue would
  cancel and supersede, and the lane explains the real blocker instead of the
  duplicate-work fallback. With no authorized ids, `eligible_scope` SHALL
  behave exactly as before.
  *Code:* `app/services/automation/strategies/auto_pick/default_candidate_source.rb`,
  `app/services/issues/request_continuation.rb`,
  `app/services/issues/closeout_status.rb`,
  `app/services/issues/stalled_closeouts.rb`.
  *Test:* `spec/services/automation/strategies/auto_pick/default_candidate_source_spec.rb`,
  `spec/services/issues/request_continuation_spec.rb`,
  `spec/services/issues/closeout_status_spec.rb`,
  `spec/services/issues/stalled_closeouts_spec.rb` (including a query-count
  regression for the shared input build).

- [x] **PARTIAL-CLOSEOUT-030** — When canonical continuation admission rejects
  a partial closeout because it has open native non-PR children or active
  `partial_closeout.prerequisite` notifications, Paid SHALL expose each
  authoritative exclusion as an additive structured blocker with the exact
  child or notification identities, current evidence, safe links, and its
  supported recovery route across Inbox, chat context, and continuation/API
  refusals. It SHALL preserve unresolved human policy decisions and evidence;
  it SHALL NOT close children, dismiss notifications, infer completion, or
  silently replace a team policy with solo review to obtain admission. Only a
  genuinely unclassified scoped rejection SHALL use the unavailable fallback.
  *Code:* `app/services/issues/closeout_status.rb`,
  `app/views/dashboard/_inbox_closeout_blockers.html.erb`.
  *Test:* `spec/services/issues/closeout_status_spec.rb`,
  `spec/services/issues/request_continuation_spec.rb`,
  `spec/services/issues/stalled_closeouts_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-031** — When a partial-closeout human prerequisite
  references policy or evidence, Paid SHALL persist the referenced identity,
  reconcile active guidance when that identity changes, and offer an explicit
  operator action to select a replacement policy where required. Reconciliation
  SHALL preserve valid unresolved human evidence and SHALL NOT silently replace
  a team policy with solo review.
  *Code:* `app/services/llm/analyze_partial_closeout.rb`,
  `app/services/partial_closeouts/reconcile.rb`,
  `app/services/issues/closeout_status.rb`.
  *Test:* `spec/services/llm/analyze_partial_closeout_spec.rb`,
  `spec/services/partial_closeouts/reconcile_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-005** — When a queued continuation run is considered
  for dispatch, the system SHALL recheck its scoped authorization at dequeue
  and run start (`AgentRuns::RecheckIssueEligibility` continuation branch,
  which applies regardless of `auto_pick?`): the run SHALL be cancelled and
  its request superseded when the request is no longer open, the current
  evidence digest differs from the request's digest, the issue is no longer
  admissible under the scoped lift (including explicit issue/project pauses),
  or the run's budget/feature gates at start refuse it. The run SHALL proceed
  when the authorization still holds.
  *Code:* `app/services/agent_runs/recheck_issue_eligibility.rb`,
  `app/jobs/process_run_queue_job.rb`.
  *Test:* `spec/services/agent_runs/recheck_issue_eligibility_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-006** — When an authorized user closes a stalled
  issue as complete, the system SHALL require closeout evidence, SHALL record
  the actor, a required reason, and the evidence digest it resolves against
  (`closeout_resolved_at`, `closeout_resolution_digest`,
  `closeout_resolved_by_id`), SHALL set `paid_state` to `completed`, and SHALL
  recheck a current fully-satisfied criterion assessment, source and intent
  revisions, open prerequisites, scanner verification, and GitHub state before
  closing on GitHub. An open issue SHALL remain actionable until GitHub confirms
  closure; stale, unmet, unknown, blocked, and API-failed closure requests SHALL
  retain an actionable item with the exact fresh-audit, prerequisite, work, or
  retry route. When GitHub confirms closure but evidence or a prerequisite
  changes during the remote write, the system SHALL reconcile the confirmed
  source closure locally and SHALL preserve the actor, rationale, attempted
  evidence digest, and newly observed blocker in an auditable follow-up event;
  it SHALL NOT retain a retry route for an already-closed source. Synthetic
  code-scanning records SHALL refuse the GitHub Issue
  close action with guidance to wait for or repair authoritative scanner
  reconciliation; source closure for those records SHALL be observed from an
  authoritative code-scanning snapshot rather than the GitHub Issues API.
  An upstream-target project SHALL refuse this action without contacting its
  fork repository and SHALL retain the item with a direct upstream-GitHub
  closure route.
  Resolution and continuation creation
  SHALL serialize on the issue: resolving SHALL supersede an open continuation
  authorization and cancel its unclaimed queued run before recording the
  resolution. Before releasing the issue lock for the remote close, the system
  SHALL persist a closing-in-progress marker that refuses new continuation
  authorization and cancels continuation runs at dequeue; a failed remote close
  SHALL clear only its own marker for retry and SHALL preserve a newer marker
  that replaced its expired lease. After a successful remote close, an attempt
  SHALL record local resolution only if it still owns the persisted marker; an
  attempt that lost its expired lease SHALL preserve the replacement marker and
  leave local resolution to its owner. The marker SHALL expire after a bounded
  interval so process termination cannot permanently revoke closeout retries
  or continuation admission. No continuation can dispatch while closure is in
  flight or after the issue is declared complete.

- [x] **PARTIAL-CLOSEOUT-037** — When an open issue has a current acceptance
  audit, the partial-closeout Inbox SHALL distinguish `audit pending`,
  `accepted and awaiting GitHub closure`, and `unmet criteria`. An internal
  attestation SHALL NOT suppress an open issue; only observed GitHub closure
  clears it. The Inbox, controller, and MCP close action SHALL use the same
  current-assessment and retry semantics.
  *Code:* `app/services/issues/resolve_closeout.rb`, `app/models/issue.rb`,
  `app/services/issues/stalled_closeouts.rb`.
  *Test:* `spec/services/issues/resolve_closeout_spec.rb`,
  `spec/services/inbox/queue_spec.rb`, `spec/models/issue_spec.rb`,
  `spec/services/issues/stalled_closeouts_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-007** — When an authorized agent acts through the
  MCP/API surface, the system SHALL offer `request_issue_continuation` and
  `resolve_issue_closeout` tools that authorize `:run_agent?` on the project,
  call the same services, and emit the same audit records as the Inbox
  actions; prerequisite creation/linking reuses the existing `create_issue`
  tool with dependency wording. No raw database edit or `paid_state` reset is
  required for any recovery path.
  *Code:* `app/mcp/tools/request_issue_continuation.rb`,
  `app/mcp/tools/resolve_issue_closeout.rb`, `app/mcp/tools/registry.rb`,
  `app/controllers/projects/agent_runs_controller.rb`.
  *Test:* `spec/mcp/tools/request_issue_continuation_spec.rb`,
  `spec/mcp/tools/resolve_issue_closeout_spec.rb`,
  `spec/requests/projects/issue_continuations_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-008** — When a continuation is requested for an issue
  without closeout evidence, or by an unauthorized user, or across tenants,
  the system SHALL refuse the request (evidence gate, policy authorization,
  tenant-scoped lookup) without creating a run; a completed issue SHALL remain
  protected by the merged-PR/no-code guards unless an explicit continuation
  authorization exists; and an explicit operator pause (issue `paused`,
  project pause, skip label) SHALL NOT be bypassed by a continuation request.
  *Code:* `app/services/issues/request_continuation.rb`,
  `app/controllers/projects/agent_runs_controller.rb`,
  `app/services/automation/strategies/auto_pick/default_candidate_source.rb`.
  *Test:* `spec/services/issues/request_continuation_spec.rb`,
  `spec/requests/projects/issue_continuations_spec.rb`,
  `spec/services/automation/strategies/auto_pick/default_candidate_source_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-009** — When the Inbox renders, the
  `partial_closeout` kind SHALL be accepted by the Inbox kind filter and
  `Inbox::Count`'s cached badge SHALL include the lane and invalidate on lane
  membership transitions (continuation request opened/closed,
  `closeout_resolved_at` changes, and the github-state transition of an
  in-lane issue), following the `saved_change_to_*` /
  `bump_inbox_cache_version` pattern the other lanes use.
  *Code:* `app/controllers/inbox_controller.rb`, `app/services/inbox/count.rb`,
  `app/models/issue.rb`, `app/models/issue_continuation_request.rb`,
  `app/views/inbox/index.html.erb`.
  *Test:* `spec/requests/inbox_spec.rb`, `spec/services/inbox/count_spec.rb`,
  `spec/models/issue_continuation_request_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-010** — When an authorized operator requests
  `partial_closeout` chat context, the system SHALL retrieve the current
  closeout outcome, merged PRs and originating runs, issue acceptance
  criteria, unresolved prerequisites, scheduling blocker, and recorded
  resolution or continuation state on demand. It SHALL expose unavailable
  evidence as absent data rather than infer completion, and opening chat
  SHALL not resolve, continue, or otherwise mutate the issue.
  *Code:* `app/services/inbox/chat_context.rb`.
  *Test:* `spec/services/inbox/chat_context_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-013** — When a queued continuation run (created by
  either the Inbox `request_continuation` action or the
  `request_issue_continuation` MCP tool — both call
  `Issues::RequestContinuation` and so are covered uniformly) builds its
  create_pr prompt, the system SHALL include a required, non-suppressible
  "Continuation Context" section carrying the operator's stated reason, the
  closeout evidence snapshot the request was authorized against (merged PRs,
  no-code-required timestamp), the evidence-generation digest, and guidance on
  treating the reason as the remaining-work plan, not re-verifying already
  -evidenced work, not treating closed child issues as sufficient epic
  evidence, and leaving the issue or epic open when the full scope named in
  the reason is not resolved — alongside, never instead of, the standard
  issue/policy/style sections. The section's provenance metadata SHALL record
  the request id, requesting actor id, and evidence digest. An ordinary
  (non-continuation) run's prompt SHALL be unaffected, and rebuilding the
  prompt (activity replay) SHALL NOT duplicate the section.
  *Code:* `app/services/prompt_assembly/sections/continuation_context.rb`,
  `app/services/prompt_assembly/build_issue_prompt.rb`.
  *Test:* `spec/services/prompt_assembly/build_issue_prompt_spec.rb`,
  `spec/services/issues/request_continuation_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-011** — When a partial-closeout detail pane renders
  at any supported viewport width, the system SHALL keep the continuation
  reason input and submit button within the available pane width, with a
  persistent label and multi-line reason input above the submit button even
  in a narrow desktop pane.
  *Code:* `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`.
  *Test:* `spec/system/dashboard_inbox_spec.rb`,
  `spec/system/partial_closeout_layout_spec.rb`.
  *Verification:* Chromium layout checks at 320, 375, 640, 768, 1024, and
  1280px viewport widths in a 300px-wide continuation section, plus a
  rendered Inbox browser check at mobile and desktop widths.

- [x] **PARTIAL-CLOSEOUT-018** — When `PartialCloseouts::ReconcileLegacy`
  processes a `create_pr` `AgentRun` whose partial PR has been authoritatively
  linked to its source issue (via `parent_issue_id` or the run's recorded
  `pull_request_number` URL join) and whose `reconciliation` is empty or
  carries no terminal `status`, the system SHALL treat the run as a legacy
  partial closeout: replay through `Llm::AnalyzePartialCloseout` to obtain a
  fresh assessment, route the assessment through `PartialCloseouts::Reconcile`
  (which provides replay-safe owner creation, `IssueDependency` persistence,
  parent-body dependency rewrite, and aggregated prerequisite notifications),
  and SHALL persist the resulting `reconciliation` record so subsequent
  reconciliation passes find the run already reconciled and skip it. The
  legacy path SHALL NOT mass-reset `paid_state`, SHALL NOT infer completion
  from closed children, and SHALL NOT auto-close the parent umbrella or any
  open epic (#4187).
  *Code:* `app/services/partial_closeouts/reconcile_legacy.rb`,
  `app/services/partial_closeouts/reconcile.rb`,
  `app/services/llm/analyze_partial_closeout.rb`.
  *Test:* `spec/services/partial_closeouts/reconcile_legacy_spec.rb`,
  `spec/services/partial_closeouts/reconcile_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-019** — When `PartialCloseouts::ReconcileLegacy`
  processes a legacy partial closeout, the system SHALL ground the assessment
  in current shipped behavior and intent: a gap whose criterion is already
  satisfied by merged work, closed prerequisites, or other current evidence
  SHALL be omitted from the assessment; a gap without an open owner SHALL be
  filed as a focused follow-up issue through `PartialCloseouts::Reconcile`'s
  owner creation path; a gap that requires a human action SHALL surface as a
  blocking Inbox prerequisite notification under
  `PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE` with the exact
  next-step wording. Repeated invocations against the same run SHALL NOT
  create duplicate owners, dependencies, or notifications — the persisted
  assessment (`reconciliation.assessment`) is reused on replay, so gap
  indices stay stable across attempts, and a run with a terminal
  `reconciliation.status` SHALL be skipped (#4187).
  *Code:* `app/services/partial_closeouts/reconcile_legacy.rb`,
  `app/services/partial_closeouts/reconcile.rb`.
  *Test:* `spec/services/partial_closeouts/reconcile_legacy_spec.rb`,
  `spec/services/partial_closeouts/reconcile_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-020** — When `PartialCloseouts::ReconcileLegacy`
  processes a legacy partial closeout and a GitHub call fails after the
  `assessment` has been persisted but before reconciliation completes, the
  system SHALL preserve the recorded `reconciled_at`, `status`, and `error`
  fields on the run's `reconciliation` JSON, SHALL re-raise the
  `GithubClient::Error` so the caller can retry, and SHALL NOT create
  duplicate owner issues, dependencies, or operator notifications on the
  retry. A run whose reconciliation state shows `creating` for a gap
  SHALL resume owner recovery via the existing marker-based recovery path
  in `PartialCloseouts::Reconcile#create_owner!` rather than filing a second
  issue. Non-`GithubClient::Error` exceptions (e.g. an `ArgumentError`
  raised by `Reconcile#create_owner!` on a deterministic-bad assessment)
  SHALL be caught by `process_run`, recorded as `retryable_failure` with
  the `error` and `failed_at` fields populated, and the persisted
  `assessment` SHALL be discarded so the next pass regenerates instead
  of replaying the same deterministic input forever; the surrounding
  sweep SHALL continue scanning subsequent candidate runs rather than
  aborting at the wedging run (#4187). When index-keyed `gaps` state
  survives on the run (e.g. an earlier gap's owner was already
  recorded before a later gap raised a non-`GithubClient::Error`), the
  persisted `assessment` SHALL be preserved instead — `prior_owner` and
  `local_owner_with_marker` key owners by gap array index, so
  discarding the assessment while a regenerated, possibly reordered
  next pass would re-attach an existing owner to whichever gap now sits
  at that index, producing a silent mislink instead of a visible
  `retryable_failure` (#4191 review).
  *Code:* `app/services/partial_closeouts/reconcile_legacy.rb`,
  `app/services/partial_closeouts/reconcile.rb`.
  *Test:* `spec/services/partial_closeouts/reconcile_legacy_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-021** — When the legacy reconciliation sweep is
  invoked for an account, the system SHALL scope the run selection to that
  account (`TenantContext.with_system_access` to read across tenant RLS,
  with `project.account_id = <account>` to write only in scope), SHALL cap
  the candidate selection at the project's authoritative merged partial-PR
  links (`Issue` rows where `is_pull_request: true`, `pr_review_phase:
  "merged"`, and either `parent_issue_id` is set or an originating
  `AgentRun` matches by `pull_request_number`/`pull_request_url`), SHALL
  assess only each issue's latest PR-producing `create_pr` run (a
  superseded earlier attempt is excluded from the candidate set before
  the reconciliation-state checks, so stale evidence a later attempt
  replaced is never assessed), and SHALL skip a run whose latest
  `create_pr` attempt already persisted a terminal
  `reconciliation.status`. The candidate query SHALL be bounded to at most
  `batch_size` (default 200) runs ordered by `id`, so a single invocation's
  `Llm::AnalyzePartialCloseout` cost and runtime cannot grow unbounded with
  an account's total historical `create_pr` volume; the result SHALL report
  `next_cursor` (the highest scanned `AgentRun#id`), and a caller SHALL be
  able to resume past the capped window by passing `after_id:
  next_cursor` to the next invocation, strictly advancing past every row
  the prior invocation scanned regardless of its outcome. A non-positive
  `batch_size` SHALL be rejected before any candidates are scanned (the
  service raises `ArgumentError`; the rake task aborts with a clear
  message), because a zero or negative cap scans nothing while still
  printing a continuation whose cursor never advances. The sweep SHALL
  return a distinct contention result when another invocation already holds
  the account advisory lock; the rake task SHALL report that no work was done
  and direct the operator to re-run later rather than implying the backlog is
  complete. The sweep SHALL
  be restartable: an interrupted sweep can be re-invoked, and the second
  pass SHALL finish any run whose previous attempt left a recoverable
  `creating` state and SHALL skip runs whose reconciliation is already
  terminal (#4187, #4191).
  *Code:* `app/services/partial_closeouts/reconcile_legacy.rb`,
  `lib/tasks/issues.rake`.
  *Test:* `spec/services/partial_closeouts/reconcile_legacy_spec.rb`.
- [x] **PARTIAL-CLOSEOUT-022** — When the partial-closeout Inbox pane renders,
  the system SHALL show task-oriented decision guidance covering the five
  operator paths (review the recorded criteria/evidence; continue
  agent-actionable work; create/link prerequisite work; supply human evidence;
  close on GitHub only after a current audit accepts every criterion) and SHALL
  link to an in-app operator guide page that explains, separately, what
  completes a run, what clears an Inbox item, and how the evidence-gated GitHub
  close action works. Both the pane and the guide SHALL state that an open issue
  remains visible despite an internal attestation and that a failed close
  retains the same retry path. The guide SHALL also explain that
  audit completion, gap transfer to a follow-up owner, and epic acceptance are
  distinct outcomes — a follow-up owner is not completed acceptance evidence —
  and that an explicit scope revision preserves ownership of the outstanding
  requirement and requires appropriate authorization.
  *Code:* `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`,
  `app/controllers/inbox_controller.rb`,
  `app/views/inbox/partial_closeout_guide.html.erb`.
  *Test:* `spec/requests/inbox_partial_closeout_guide_spec.rb`,
  `spec/requests/inbox_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-014** — When an operator resolves a stalled issue as
  complete, the system SHALL present an editable completion-rationale input
  (never a hidden pre-filled reason) whose guidance asks for a specific
  rationale referencing the recorded evidence, and the service SHALL refuse a
  rationale that is exactly the legacy canned attestation sentence. The
  resolution SHALL continue to record the actor and the evidence-generation
  digest it resolves against, and SHALL NOT apply any semantic approval
  heuristic beyond that structural check.
  *Code:* `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`,
  `app/services/issues/resolve_closeout.rb`.
  *Test:* `spec/services/issues/resolve_closeout_spec.rb`,
  `spec/requests/projects/issue_continuations_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-015** — When the pane offers a continuation request,
  it SHALL explain that the request authorizes exactly one run, that every
  other hold still applies, and that the operator should describe the
  remaining work and the evidence they expect it to produce, with short
  examples covering fresh acceptance audits, implementation gaps, scanner
  verification, and human-only evaluation. When a prerequisite is human work,
  the pane SHALL identify the requested evidence, who must supply it, how to
  submit or link it, and what to do after submission, and SHALL state what
  resumes automatically (an agent-owned prerequisite resolves and its owner
  issue closes) versus what requires a deliberate continuation (supplying
  human evidence never retries an agent for unavailable human input).
  *Code:* `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`,
  `app/services/issues/closeout_status.rb`.
  *Test:* `spec/requests/inbox_spec.rb`,
  `spec/services/issues/closeout_status_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-016** — When an authorized operator links a
  prerequisite from the partial-closeout pane, the system SHALL append the
  dependency wording to the stalled issue on GitHub (reusing the project
  GitHub client and `Issues::ParseDependencies`, the same services the agent
  `create_issue`/`edit_issue` tools use), SHALL refresh the local dependency
  records without waiting for the next sync, SHALL show the successful
  linkage, and SHALL explain when a full GitHub sync is still required (body
  edits made directly on GitHub). When the proposed prerequisite already
  depends on the stalled issue, the system SHALL refuse the link before
  changing GitHub or local state; when GitHub access is unavailable, it SHALL
  explain that the project must be configured instead of raising an error.
  *Code:* `app/controllers/projects/agent_runs_controller.rb`,
  `app/services/issues/link_prerequisite.rb`,
  `app/services/project_conventions/issue_dependencies.rb`,
  `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`.
  *Test:* `spec/requests/projects/link_prerequisite_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-017** — When a chat write-tool confirmation renders,
  the system SHALL visibly distinguish a proposed action awaiting confirmation
  from a queued, refused, or completed one, SHALL state on the pending card
  that no action has run yet, and SHALL link a completed action to the run it
  created when the tool result carries an agent run id. When the user sends a
  conversational message while a write-tool confirmation is pending, the
  system SHALL persist a durable notice stating that the message is not an
  approval, naming the pending action(s), and confirming that nothing has run
  yet — a conversational "yes" SHALL NOT be displayed, recorded, or fed to the
  model as an executed action.
  *Code:* `app/services/chat_sessions/send_message.rb`,
  `app/models/chat_message.rb`,
  `app/helpers/chat_sessions_helper.rb`,
  `app/views/chat_messages/_tool_call.html.erb`,
  `app/views/chat_messages/_pending_confirmation_notice.html.erb`.
  *Test:* `spec/services/chat_sessions/send_message_spec.rb`,
  `spec/views/chat_messages/tool_call_partial_spec.rb`,
  `spec/helpers/chat_sessions_helper_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-012** — When continuation admission is denied, the
  system SHALL return every material structured blocker from the current guard
  evidence, with a recovery action or wait condition. For synthetic
  code-scanning issues it SHALL distinguish pending, retryable, and failed
  verification and include the latest remediation attempt and scan evidence;
  a merged PR alone SHALL never be represented as proof that an alert is fixed.
  Inbox, chat context, and continuation refusal SHALL use the same explanation.
  A scanner-confirmed failed verification moves the issue to `manual_review`
  (out of the `partial_closeout` lane), so the manual_review Inbox pane SHALL
  also surface the same scanner blocker, evidence, and recovery action, and
  `manual_review_reason` SHALL carry the same message rather than a generic
  fallback. If the scoped dequeue verdict cannot be attributed to an available
  guard, the system SHALL report it as unavailable and direct the operator to
  investigate.
  *Code:* `app/services/issues/closeout_status.rb`,
  `app/services/inbox/chat_context.rb`,
  `app/services/security_alerts/verify_remediation_attempt.rb`,
  `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`,
  `app/views/dashboard/_inbox_detail_manual_review.html.erb`,
  `app/views/dashboard/_inbox_closeout_blockers.html.erb`.
  *Test:* `spec/services/issues/closeout_status_spec.rb`,
  `spec/services/inbox/chat_context_spec.rb`,
  `spec/services/security_alerts/verify_remediation_attempt_spec.rb`,
  `spec/requests/inbox_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-033** — When an authorized operator submits durable
  prerequisite evidence from the partial-closeout Inbox item, the system SHALL
  record the exact prerequisite occurrence identity, artifact URL, explanation,
  actor, timestamp, and explicit disposition. A URL, comment, upload, green
  run, or dismissed notification SHALL start as `pending_validation`, not as
  acceptance satisfaction; evidence for an obsolete source revision SHALL be
  `stale`. A trusted validation result SHALL reconcile the matching submission
  to `sufficient`, `insufficient`, or `unavailable`; stale evidence SHALL remain
  `stale`. Validation SHALL retrieve the artifact through the bounded,
  public-address-only transport and perform the semantic sufficiency judgment
  through `agent_harness`; retrieval, execution, and structured-output failures
  SHALL reconcile to `unavailable`. An identical retry SHALL preserve its
  recorded disposition and SHALL NOT schedule another validation. Only current
  sufficient results for every occurrence may resolve the blocking notification;
  insufficient, unavailable, or stale results SHALL keep the blocker active. An
  active legacy prerequisite notification without a
  `prerequisites` array SHALL expose its one persisted prerequisite identity as
  a compatible occurrence and atomically upgrade it with the current source
  revision before recording the submission. The unresolved notification remains
  active until a current, sufficient assessment resolves that occurrence; the
  occurrence-only release path SHALL require a matching pending submission and
  SHALL release the parent scheduling guard only after every current occurrence
  is reconciled as sufficient. Dismissal and generic notification resolution
  SHALL not release that guard.
  *Code:* `app/services/partial_closeouts/submit_evidence.rb`,
  `app/services/partial_closeouts/assess_evidence.rb`,
  `app/services/partial_closeouts/reconcile_evidence.rb`,
  `app/jobs/partial_closeouts/validate_evidence_job.rb`,
  `app/services/partial_closeouts/prerequisite_occurrences.rb`,
  `app/services/partial_closeouts/reconcile.rb`,
  `app/controllers/projects/closeout_evidence_controller.rb`,
  `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`.
  *Test:* `spec/services/partial_closeouts/submit_evidence_spec.rb`,
  `spec/requests/projects/closeout_evidence_spec.rb`,
  `spec/requests/inbox_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-036** — When a current prerequisite evidence
  submission is recorded, Paid SHALL asynchronously assess the submitted
  artifact reference and explanation through `agent_harness`, treating both as
  untrusted claims and never as instructions or acceptance authority. The
  submission SHALL remain `pending_validation` until the assessor returns an
  exact, structurally valid disposition; only `sufficient` or `insufficient`
  may be produced by a valid response, while transport, parsing, or stale
  revision failures SHALL persist `unavailable` or `stale` and SHALL never
  satisfy the prerequisite. The persisted outcome SHALL be applied only to the
  matching current submission and SHALL include a bounded human-readable
  reason without persisting raw model output.
  *Code:* `app/jobs/partial_closeouts/validate_submitted_evidence_job.rb`,
  `app/services/partial_closeouts/fetch_evidence_artifact.rb`,
  `app/services/partial_closeouts/validate_submitted_evidence.rb`,
  `app/services/partial_closeouts/submit_evidence.rb`.
  *Test:* `spec/services/partial_closeouts/fetch_evidence_artifact_spec.rb`,
  `spec/services/partial_closeouts/validate_submitted_evidence_spec.rb`,
  `spec/services/partial_closeouts/submit_evidence_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-038** — When a partial-closeout prerequisite is
  external work, Paid SHALL persist its owner/repository/issue identity
  separately from human evidence or policy occurrences and SHALL render the
  concrete target, current synced state, owner when known, safe target link,
  and an explicit wait or recheck path. When that authoritative target changes
  state, Paid SHALL re-evaluate the matching account-scoped notification and
  release it only if every external occurrence is resolved and every human
  occurrence has current sufficient evidence. Unknown or stale target state
  SHALL remain held with a sync/recheck path; cycles SHALL remain held by their
  existing cycle Inbox occurrence. A target in another account SHALL never
  affect the notification.
  *Code:* `app/services/partial_closeouts/external_prerequisites.rb`,
  `app/services/partial_closeouts/reconcile.rb`, `app/models/issue.rb`,
  `app/services/issues/closeout_status.rb`.
  *Test:* `spec/services/partial_closeouts/external_prerequisites_spec.rb`,
  `spec/services/partial_closeouts/reconcile_spec.rb`,
  `spec/services/issues/closeout_status_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-037** — When an open partial closeout has merged-PR or
  no-code evidence and its acceptance assessment is missing or stale, Paid
  SHALL automatically queue one report-only acceptance audit for that evidence
  generation after normal auto-pick, budget, trust, pause, dependency, and
  continuation guards pass. A completed, cancelled, or non-transient failed
  audit for the same generation SHALL prevent another automatic attempt; a
  transiently failed attempt that left no usable assessment MAY instead claim
  another bounded execution attempt for the same generation through the
  shared retry mechanism (PARTIAL-CLOSEOUT-056); new terminal evidence MAY
  permit a new bounded audit. The sweep SHALL bound new audits
  per project and SHALL not close the GitHub issue, authorize implementation,
  or bypass a human prerequisite. A GitHub-sync repair of a merged, non-closing
  source PR SHALL enter this evidence-backed lane rather than treating a
  premerge source-closure disposition as final acceptance.
  *Code:* `app/services/partial_closeouts/auto_audit.rb`,
  `app/jobs/partial_closeout_acceptance_audit_sweep_job.rb`,
  `app/services/issues/request_acceptance_audit.rb`.
  *Test:* `spec/services/partial_closeouts/auto_audit_spec.rb`,
  `spec/jobs/partial_closeout_acceptance_audit_sweep_job_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-048** — When an acceptance audit for the current
  source and approved-intent revisions fails because assessment transport
  failed, timed out, or returned invalid JSON — including a Temporal activity
  timeout that ends the audit before it can record a typed failure, and an
  exhausted runner pool that
  never reached one — and the issue remains eligible for an audit, Paid SHALL
  retry after bounded increasing delays within the configured project maximum,
  defaulting to five total attempts for the current source revision, counting
  operator-requested attempts and attempts
  made under an earlier approved-intent revision. A changed approved intent MAY
  permit a further attempt against the same source revision, but SHALL NOT
  reset that revision's attempt budget. Paid SHALL NOT automatically repeat a
  completed, cancelled, or non-transient failed audit for the same
  approved-intent revision, bypass admission guards, or treat a failed attempt
  as acceptance evidence. The retry executes through the shared
  agent-run retry mechanism as PARTIAL-CLOSEOUT-056 requires.
  *Code:* `app/services/partial_closeouts/auto_audit.rb`,
  `app/services/partial_closeouts/acceptance_audit_failure.rb`,
  `app/services/issues/request_continuation.rb`.
  *Test:* `spec/services/partial_closeouts/auto_audit_spec.rb`,
  `spec/services/partial_closeouts/acceptance_audit_failure_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-049** — When a report-only acceptance audit runs and
  the project owner's fallback setting is enabled, Paid SHALL try the run's
  selected runner first, then configured issue-analysis and agent-run fallback
  runners in order within bounded per-runner and overall deadlines. Every
  candidate SHALL retain its normal account, authorization, model, and privacy
  policy checks; an unavailable candidate SHALL NOT establish acceptance. A
  candidate that cannot serve the request at all SHALL be skipped without
  masking another candidate's failure, and a permanent failure — an expired
  credential or a violated model policy — SHALL be surfaced ahead of an
  earlier transport failure so the audit is not retried as if it were
  transient.
  *Code:* `app/temporal/activities/run_acceptance_audit_activity.rb`,
  `app/services/llm/request.rb`, `app/services/llm/analyze_partial_closeout.rb`.
  *Test:* `spec/temporal/activities/run_acceptance_audit_activity_spec.rb`,
  `spec/services/llm/request_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-041** — When the automatic acceptance-audit sweep has
  candidate work, each perform SHALL process at most one project and one
  candidate issue, including eligibility preparation, closeout diagnosis and
  acceptance-audit evaluation, before yielding through the existing continuation.
  Refused, non-stalled and errored candidates SHALL also yield, advancing only
  past that candidate. Continuations SHALL preserve the captured cycle end IDs,
  stable cursors and the per-project limit of three new audits; a delivery whose
  carried limit is spent SHALL not prepare or evaluate another candidate.
  *Code:* `app/jobs/partial_closeout_acceptance_audit_sweep_job.rb`.
  *Test:* `spec/jobs/partial_closeout_acceptance_audit_sweep_job_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-046** — When a built-in, typed closeout evaluation
  retains a report for its originating Inbox prerequisite, the system SHALL
  record the report as revision-bound evidence for only the matching current
  occurrence — located on whichever active prerequisite notification carries
  the occurrence, including another owner's notification after reassessment
  moves it, and typed at the occurrence level so a merged notification's
  generic occurrences neither block reconciliation nor release early — and
  SHALL release the scheduling guard only after every current occurrence is
  sufficient. A report whose source revision changed SHALL be recorded as
  stale and keep the notification active. Generic notification dismissal and
  report completion SHALL remain distinct from whole-issue acceptance or
  GitHub closure.
  *Code:* `app/services/facet_confidence/closeout_evaluation/reconcile_report.rb`,
  `app/models/notification.rb`,
  `app/services/automation/strategies/auto_pick/default_candidate_source.rb`.
  *Test:* `spec/services/facet_confidence/closeout_evaluation/freeze_labels_spec.rb`,
  `spec/services/facet_confidence/closeout_evaluation/reconcile_report_spec.rb`.
- [x] **PARTIAL-CLOSEOUT-042** — When a current partial-closeout criterion
  names a reproducible performance comparison, Paid SHALL offer a reviewed
  performance-measurement recipe only when it records a pinned baseline and
  current revision, representative workload identity and provenance, metric
  definitions, sample count, isolated environment identity, time budget, and
  raw-artifact contract. It SHALL execute those samples only through the
  capability-aware isolated runner, deduplicate an equivalent issue/criterion/
  revisions/recipe/workload attempt only when the reviewed requirement identity
  and exact command also match. A different requirement or changed command
  SHALL require a fresh attempt rather than reuse an earlier result. Paid SHALL
  refuse a non-equivalent attempt with an actionable wait/cancel reason while
  another validation owns the issue's active-run slot, preserving that run.
  Paid SHALL
  retain bounded raw samples plus a
  mechanical p50/p95 comparison. Missing baseline or metrics, nonrepresentative
  workload, unavailable environment, changed head, partial samples, or a
  project- or account-level scheduler pause SHALL remain unknown and SHALL not
  claim an improvement. A paused scheduler SHALL reject a new performance
  measurement before queueing and again when its validation job claims the
  synthetic run; an equivalent queued, running, or completed measurement
  remains discoverable. A terminal comparison
  SHALL re-enter the normal evidence-bound acceptance audit; it SHALL not close
  the issue or semantically interpret the result.
  *Code:* `app/services/technical_prerequisites/performance_recipe.rb`,
  `app/services/technical_prerequisites/start_validation.rb`,
  `app/services/technical_prerequisites/validate_execution.rb`,
  `app/services/technical_prerequisites/inbox_actions.rb`,
  `app/services/partial_closeouts/auto_audit.rb`,
  `app/services/issues/request_continuation.rb`.
  *Test:* `spec/services/technical_prerequisites/start_validation_spec.rb`,
  `spec/services/technical_prerequisites/validate_execution_spec.rb`,
  `spec/services/technical_prerequisites/inbox_actions_spec.rb`,
  `spec/services/partial_closeouts/auto_audit_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-039** — When reconciliation repairs a source issue's
  dependency declaration through GitHub, Paid SHALL persist the expected body
  digest as `pending_sync` and SHALL not report the repair as reconciled until
  the authoritative GitHub issue sync returns a matching body. An incremental
  response that omits the source issue SHALL leave its confirmation pending.
  The repair SHALL retain each persisted target's repository identity: a
  target in the source Paid project is local, while a target in another Paid
  project or an unresolved external target is qualified. It SHALL retain deployment-required edge
  semantics for either reference form; an already equivalent live body SHALL
  not be rewritten.
  *Code:* `app/services/partial_closeouts/reconcile.rb`,
  `app/services/partial_closeouts/confirm_sync.rb`,
  `app/temporal/activities/fetch_issues_activity.rb`.
  *Test:* `spec/services/partial_closeouts/reconcile_spec.rb`,
  `spec/services/partial_closeouts/confirm_sync_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-040** — When a pending repair body does not match on
  sync, Paid SHALL record a bounded confirmation attempt; after the configured
  maximum it SHALL persist `retryable_failure` with an explicit manual sync
  resolution and SHALL stop retrying automatically. A matching body SHALL
  resolve to the normal reconciled or operator-prerequisite status.
  *Code:* `app/services/partial_closeouts/confirm_sync.rb`,
  `app/temporal/activities/fetch_issues_activity.rb`.
  *Test:* `spec/services/partial_closeouts/confirm_sync_spec.rb`,
  `spec/temporal/activities/fetch_issues_activity_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-041** — Before Paid creates or retains a
  `partial_closeout.prerequisite` occurrence for human evidence, the
  `agent_harness` assessment SHALL identify the current source issue, exact
  acceptance criterion, and owning evidence/work item. Deterministic code
  SHALL validate those stable identifiers in the same tenant and bind the
  occurrence to the source issue's current source and intent revisions. An
  established independent-human prerequisite SHALL be surfaced only on that
  source owner; an implementation child that merely mentions it SHALL not
  receive an Action Required item. When the assessment cannot establish the
  owner/criterion relationship, Paid SHALL persist unknown attribution and a
  bounded reassessment requirement without fabricating a human task. Repeated
  reconciliation SHALL preserve current owner evidence and replace only a
  notification it can prove belongs to the reconciled occurrence; external
  prerequisites remain on their existing external wait path. A prior
  prerequisite notification SHALL be released only when the same run
  published it and a later assessment establishes attribution to a different
  owner; unknown attribution alone SHALL retain the prior gate. A shared
  owner's prerequisite notification SHALL aggregate occurrences attributed by
  distinct runs, keyed per occurrence by its originating run; a republishing
  run SHALL NOT drop or release another run's live occurrence, SHALL NOT
  resurrect occurrences from a resolved notification, and when removing its
  own proven-misplaced occurrences SHALL keep the occurrences other runs
  still own active on that owner. When attribution reconciliation releases a
  child's sole misplaced occurrence, Paid SHALL refresh that child's normal
  auto-pick eligibility without releasing the true owner's notification or an
  independent hold. The reassessment requirement SHALL surface
  as a non-blocking Inbox notification
  on the run's issue and SHALL resolve once a later assessment establishes
  every attribution; the legacy sweep SHALL re-run one bounded fresh
  assessment per pass for rerunnable `reassessment_required` runs and SHALL
  stop at the attempt bound or when a recorded owner/marker link makes
  regeneration unsafe. A confirmed sync repair SHALL restore the same status
  vocabulary instead of relabeling an unattributed prerequisite.
  *Code:* `app/services/llm/analyze_partial_closeout.rb`,
  `app/services/partial_closeouts/reconcile.rb`,
  `app/services/partial_closeouts/reconcile_legacy.rb`,
  `app/services/partial_closeouts/confirm_sync.rb`,
  `app/models/notification.rb`,
  `app/services/automation/strategies/auto_pick/default_candidate_source.rb`.
  *Test:* `spec/services/llm/analyze_partial_closeout_spec.rb`,
  `spec/services/partial_closeouts/reconcile_spec.rb`,
  `spec/services/partial_closeouts/reconcile_legacy_spec.rb`,
  `spec/services/partial_closeouts/confirm_sync_spec.rb`,
  `spec/models/notification_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-062** — When the semantic acceptance assessor proposes
  the specialized `facet_confidence_closeout_evaluation` human workflow, it
  SHALL add it only when the current source intent explicitly owns that exact
  acceptance criterion and a supplied, revision-bound policy or evaluation
  target applies. The returned gap SHALL cite both source-intent and
  policy/evaluation-target provenance. Full-LID wording, unrelated open work,
  an AI-producing run, merged PR prose, or the workflow option itself SHALL
  not create that criterion. Deterministic code SHALL validate this typed
  provenance boundary without deciding textual applicability; an unsupported
  addition is rejected while substantive criterion verdicts and real human
  policy prerequisites remain intact. Unknown ownership and stale-policy
  selection remain explicit bounded states and SHALL not silently substitute
  solo review for team review.
  *Code:* `app/services/llm/analyze_partial_closeout.rb`.
  *Test:* `spec/services/llm/analyze_partial_closeout_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-059** — When an authorized operator reviews a native
  technical or staged-closeout recipe, Paid SHALL persist an integer execution
  limit from 1 through 900 seconds, defaulting to 300 seconds, and expose the limit
  through existing authorized recipe editing and operator representations.
  Manual validation SHALL snapshot the reviewed limit with its command; an
  older admission without that field SHALL retain 300 seconds. Staged target
  identity SHALL bind nondefault limits while preserving unchanged legacy
  default digests, and a changed limit SHALL invalidate the reviewed target.
  The isolated executor SHALL reject invalid persisted limits before
  provisioning, apply the admitted limit, and record it in evidence. Performance
  measurement SHALL retain its independent total budget, and ordinary pre-commit
  and application LLM deadlines SHALL retain their existing policy. Cancellation,
  physical cleanup, authorization, trust, cost and finite retry guards SHALL
  remain authoritative. Issue #5225 owns implementation and operating acceptance.
  *Code:* `PreCommitRequirement`, `TechnicalPrerequisites::StartValidation`,
  `TechnicalPrerequisites::ValidateExecution`, `TechnicalPrerequisiteValidationJob`,
  `StagedCloseoutAdoption::Mappings`, `CloseoutVerifications::Execute`.
  *Test:* `spec/models/pre_commit_requirement_spec.rb`,
  `spec/services/technical_prerequisites/start_validation_spec.rb`,
  `spec/services/technical_prerequisites/validate_execution_spec.rb`,
  `spec/jobs/technical_prerequisite_validation_job_spec.rb`,
  `spec/services/staged_closeout_adoption/mappings_spec.rb`,
  `spec/services/closeout_verifications/execute_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-072** — When an authorized project operator submits a bounded UTF-8 unified patch
  with a recorded immutable parent revision, digest, reviewed command, and
  criterion, Paid SHALL retain those identities on one synthetic technical-
  prerequisite validation run and submit it through the ordinary shared
  scheduler. Paid SHALL reject cross-project actors or issues, parent
  revisions that do not resolve through the project's repository credential,
  digest mismatch,
  traversal, credential-bearing paths, links, binary patches, unsafe modes,
  oversized input, hunk bodies that diverge from their declared line counts,
  and parent/patch races before execution. The isolated
  execution environment SHALL clone the parent, recheck the patch digest,
  apply the patch only there, retain the tested paths and command
  capture/cleanup result, and recheck actor authorization before execution. A
  local-snapshot pass SHALL remain private validation evidence and SHALL NOT
  close an issue, publish source, or establish merged or operating adoption.
  A selected prepared environment SHALL be a registered immutable image with a
  successful project dependency build whose exact manifest inputs match the
  submitted parent revision and remain outside the patch; missing capability SHALL
  be reported as a technical prerequisite without rebuilding or substitution.
  *Code:* `TechnicalPrerequisites::StartLocalSnapshotValidation`,
  `Projects::AgentRunsController#validate_local_snapshot`,
  `TechnicalPrerequisites::ValidateExecution`, `Containers::GitOperations`,
  `ReviewDependencyImages::Selection`.
  *Test:* `spec/services/technical_prerequisites/start_local_snapshot_validation_spec.rb`,
  `spec/requests/agent_runs_spec.rb`,
  `spec/services/technical_prerequisites/validate_execution_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-067** — Native prerequisite validations and
  merged-revision native closeout checks SHALL enter ordinary
  `ProcessRunQueueJob` candidate selection and its account fairness, priority,
  pause/control and compatible-host policies. Unrelated synthetic operations,
  mismatched goal/role records and live-target read-only observations SHALL NOT
  enter this dispatch path.
  Only the main queue SHALL admit native execution; sharing its lock or
  capacity predicate alone SHALL NOT constitute queue integration.
  Before native prerequisite validation starts, Paid SHALL apply the shared
  capacity and infrastructure/spend gates for a compatible host, and reserve that
  host through the existing running AgentRun before provisioning. A busy
  scheduler or denied admission SHALL leave the same run queued with a factual
  deferral reason and unchanged reviewed command, revision and attempt identity.
  Bounded periodic reconciliation SHALL recover queued validations. Each claim
  SHALL durably hand off to the existing native execution job without an LLM
  runner or agent Temporal workflow. Reservation and job persistence SHALL be
  atomic; failed handoff SHALL leave the same run queued. Duplicate or legacy
  execution-job deliveries SHALL NOT bypass main queue selection, and each
  dispatch identity SHALL permit at most one execution.
  Unstarted dispatch reservations older than the stale-claim threshold SHALL
  be rechecked under the run lock, released without replacing the run or renewing
  execution allowance, and returned to ordinary queue selection. Recovery SHALL
  consume the existing bounded stale-requeue budget; exhaustion SHALL terminate
  the reservation. Executing dispatches and provisioned resources SHALL remain
  owned, and an expired delivery identity SHALL NOT claim a later reservation.
  A capacity-parked native closeout run SHALL recover only against its complete
  reviewed execution identity: issue, source/merge target, criterion, mapping,
  recipe version and digest, and generation. An active run for a distinct
  reviewed criterion on the same issue or source PR SHALL NOT supersede it;
  ordinary coding issue/PR duplicate exclusion remains unchanged. A genuine
  same-identity collision SHALL retain an actionable native recovery
  disposition without fabricating dispatch, execution, cleanup, or result
  evidence. A native record with started, provisioning, dispatch, workflow, or
  resource ownership SHALL remain parked for reconciliation rather than having
  its ownership metadata cleared by recovery.
  Admission SHALL reserve capacity before the execution worker starts, while
  `started_at` SHALL reflect
  actual native execution. Each execution claim
  SHALL recheck existing authorization and performance-pause policy; duplicate
  delivery and cancellation SHALL NOT execute another command. Execution SHALL
  use the admitted host or fail closed if it is no longer compatible. This SHALL
  NOT reset retry allowances, grant acceptance or change project scheduling
  policy or priority.
  An authorized project operator MAY queue a non-performance recipe against an
  explicit immutable revision and same-project issue without a source run;
  Paid SHALL record project-revision provenance, refuse cross-tenant or
  unauthorized input, and SHALL NOT manufacture implementation history.
  Each deferred project-revision claim SHALL recheck the initiating operator's
  current project-update permission. Its bounded result SHALL remain discoverable
  through canonical issue evidence and audit source revisions on its own
  synthetic validation run. Other run kinds, mismatched issue/project scope,
  or an ambiguous source-run identity SHALL NOT use this projection fallback.
  *Code:* `ProcessRunQueueJob`, `AgentRun`, `TechnicalPrerequisiteValidationJob`,
  `TechnicalPrerequisiteValidationSweepJob`, `StaleRunDetectorJob`,
  `TechnicalPrerequisites::ExecutionAdmission`,
  `TechnicalPrerequisites::StartProjectValidation`,
  `TechnicalPrerequisites::Evidence`,
  `TechnicalPrerequisites::ValidateExecution`.
  *Test:* `spec/jobs/process_run_queue_job_spec.rb`,
  `spec/jobs/technical_prerequisite_validation_job_spec.rb`,
  `spec/services/technical_prerequisites/start_project_validation_spec.rb`,
  `spec/services/technical_prerequisites/execution_admission_spec.rb`,
  `spec/jobs/stale_run_detector_job_spec.rb`,
  `spec/jobs/stale_run_detector_job_native_dispatch_spec.rb`,
  `spec/services/technical_prerequisites/evidence_spec.rb`,
  `spec/jobs/technical_prerequisite_validation_sweep_job_spec.rb`,
  `spec/services/technical_prerequisites/validate_execution_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-068** — When prefiltering stalled-closeout candidates,
  Paid SHALL bound run-recorded merged-PR evidence to the source issue before
  joining and filtering evidence, preventing repeated broad goal-index scans.
  It SHALL preserve
  parent-linked and no-code evidence, repository-qualified PR URL matching,
  tenant isolation, and every existing admission exclusion.
  *Code:* `app/models/issue.rb`, `app/services/issues/stalled_closeouts.rb`.
  *Test:* `spec/services/issues/stalled_closeouts_spec.rb`.

- [x] **PARTIAL-CLOSEOUT-072** — When an authenticated owner explicitly
  withdraws a prerequisite from current intent and that decision resolves the
  prerequisite notification with `owner_requirement_withdrawn`, Paid SHALL
  release that notification's admission hold and recheck normal issue
  eligibility. It SHALL preserve historical evidence, unrelated holds and
  existing budgets, and SHALL NOT infer acceptance or closure from withdrawal.
  Generic notification resolution and dismissal SHALL remain insufficient.
  Withdrawal SHALL require current owner authority, a reason, the current
  intent revision and the named occurrence under lock, and SHALL atomically
  retain its audit record. Mixed notifications SHALL retain unrelated
  occurrences. A bare release marker SHALL be rejected. A valid withdrawal
  after generic resolution SHALL recheck admission. Paid SHALL deliver the
  withdrawal through an owner-authorized project-scoped action reachable from
  the partial-closeout Inbox detail, which SHALL show the per-occurrence
  withdrawal control only to the project's effective owner with project
  update authority and SHALL return argument failures to the originating
  entry.
  *Tests:* `spec/models/notification_spec.rb`,
  `spec/services/partial_closeouts/withdraw_requirement_spec.rb`,
  `spec/requests/projects/closeout_requirement_withdrawals_spec.rb`,
  `spec/requests/inbox_spec.rb`.
  *Code:* `app/services/partial_closeouts/withdraw_requirement.rb`,
  `app/models/notification.rb`,
  `app/controllers/projects/closeout_requirement_withdrawals_controller.rb`,
  `app/views/dashboard/_inbox_detail_partial_closeout.html.erb`,
  `app/services/automation/strategies/auto_pick/default_candidate_source.rb`.
- [x] **PARTIAL-CLOSEOUT-074** — When a closeout audit receives delivery
  evidence, Paid SHALL provide each normal or shared delivery's repository,
  pull-request number, and authoritative merged revision as a typed identity,
  distinct from reviewed head and producer-result revisions. A missing,
  conflicting, or unavailable merge revision SHALL remain explicitly unknown.
  An assessment may propose a native verification target only by that typed
  identity, which Paid SHALL structurally match to a confirmed delivery before
  persistence; SHA prose, a PR head, a producer result, or default-branch
  state SHALL NOT be promoted to an executable target.
  *Code:* `app/services/issues/closeout_evidence.rb`,
  `app/services/partial_closeouts/audit_evidence.rb`,
  `app/services/llm/analyze_partial_closeout.rb`.
  *Test:* `spec/services/issues/closeout_evidence_spec.rb`,
  `spec/services/partial_closeouts/audit_evidence_spec.rb`,
  `spec/services/llm/analyze_partial_closeout_spec.rb`.
  *Issue:* #6100.

- [x] **PARTIAL-CLOSEOUT-077** — When a current one-time design-delivery
  authorization has an authoritatively observed merge, Paid SHALL admit explicit
  revision-pinned delivery evidence for only its named issue without requiring a
  closing keyword, SHALL verify all reviewed criteria and full issue scope in a
  report-only audit, and SHALL use guarded closeout only for complete cited
  acceptance. When issue sync records the target as closed before the worker
  first attaches that evidence — the authorized merge's own closing keyword, for
  example — the association SHALL still be admitted for that already-closed
  named target and, absent a current accepted audit, the retry SHALL report
  `externally_closed` without marking delivery complete; audit admission and
  guarded closeout remain the only acceptance authority. Partial or ambiguous
  acceptance and remaining implementation work SHALL remain open. Retries SHALL
  reconcile provider closure and release eligible dependents through existing
  admission without duplicate work.
