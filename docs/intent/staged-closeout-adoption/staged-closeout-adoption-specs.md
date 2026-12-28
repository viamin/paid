# EARS Specs: Staged Closeout Adoption

- [x] **STAGED-CLOSEOUT-ADOPTION-018** — An enabled recipe excluded from ordinary
  pre-commit execution SHALL remain eligible for an authorized merged-revision
  mapping. Approval and target revalidation SHALL reject a pre-merge mapping
  whose recipe does not run before commits. Existing criterion, scope, review,
  phase, freshness and execution-budget guards SHALL remain required.
  *Test:* `spec/services/staged_closeout_adoption/mappings_spec.rb`,
  `spec/jobs/closeout_verification_job_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-017** — When assessing reviewed required-stage criteria, the analyzer SHALL require every bound criterion key exactly once without paraphrasing, and reject missing, renamed or duplicate identities through existing bounded response validation. A current all-satisfied historical report missing required keys MAY obtain a normal report-only repair when every required check is current, complete and successful; automatic repair SHALL retain prior reports/admissions and count them toward the existing per-source audit attempt cap. Valid unmet/unknown results SHALL NOT trigger this repair or authorize implementation or closure.
  *Test:* `spec/services/llm/analyze_partial_closeout_required_criteria_spec.rb`, `spec/services/issues/auto_resolve_closeout_staged_retry_spec.rb`.
  *Issue:* #5194.

- [x] **STAGED-CLOSEOUT-ADOPTION-006** — When an authorized maintainer opens project acceptance-check settings, Paid SHALL provide HTML controls to inspect and change enrollment, review or replace a mapping using current criteria and permitted registry targets, revoke a mapping, and inspect revision history with reviewer identity, time and eligibility reasons; equivalent JSON actions SHALL remain available.
  *Test:* `spec/requests/projects/staged_closeout_adoptions_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-007** — When a reviewed mapping is changed or admitted, Paid SHALL reject in-place changes to its reviewed inputs and reject admission for a different source issue, project, account or enrollment.
  *Test:* `spec/services/staged_closeout_adoption/mappings_eligibility_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-001** — When a project has no staged-closeout enrollment, it SHALL be disabled, regardless of auto-merge or auto-pick settings.
  *Test:* `spec/services/staged_closeout_adoption/enroll_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-002** — When an authorized maintainer enables, disables, approves, changes, or revokes staged-closeout adoption, Paid SHALL persist the actor and time and retain superseded mapping history.
  *Test:* `spec/services/staged_closeout_adoption/mappings_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-003** — When a mapping is reviewed, Paid SHALL accept only a current stable criterion, permitted registry target with pinned version and digest, matching stage/phase, and project/account scope; untrusted proposals and historical keys synthesized only for display SHALL not approve it.
  *Test:* `spec/services/staged_closeout_adoption/mappings_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-004** — When an enrollment is disabled, a mapping is replaced or revoked, its target changes, or the latest persisted report omits its criterion, mapping admission SHALL reject it with an inspectable reason while retaining history.
  *Test:* `spec/services/staged_closeout_adoption/mappings_eligibility_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-005** — When a project or account with reviewed staged-closeout mappings is deleted, Paid SHALL delete its mappings, source issues, enrollment, and owning tenant records without a dependency-order failure. Removing a source issue or measurement SHALL clear optional measurement links on retained run history before deleting the referenced attempt.
  *Test:* `spec/models/project_spec.rb`, `spec/models/trusted_measurement_attempt_closeout_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-008** — When the curated Fully Automatic (`solo_automated`) profile is planned or (re)applied, Paid SHALL treat staged-closeout enrollment as an explicit profile target — enabled by Fully Automatic and explicitly off for every other curated profile — persist the enrollment through the authorized profile workflow with reviewer identity and revision history, serialize concurrent first enrollment creation, restore the prior value on profile rollback, and skip and report only the enrollment target when the caller lacks project-update authority so other profile targets still apply. Paid SHALL NOT enable a deployment executor, Operations remediation, or bypass a disabled phase or missing required authorization; absent an approved mapping or available target the project SHALL receive an inspectable waiting reason.
  *Test:* `spec/services/configuration/profiles/solo_automated_staged_enrollment_spec.rb`, `spec/services/staged_closeout_adoption/enrollment_target_spec.rb`, `spec/services/automation/effective_policy_staged_verification_spec.rb`, `spec/services/configuration_profiles/applier_staged_enrollment_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-009** — When Paid authoritatively observes a source PR merge for an enabled project, it SHALL admit one queued synthetic `closeout_verification` run for every eligible current `merged_revision` mapping, pinning project, source issue, criterion, source PR, observed merged SHA, recipe version, and recipe digest; it SHALL not dispatch that run through ordinary agent execution.
  *Test:* `spec/services/closeout_verifications/admit_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-010** — When the same merge is observed by Paid auto-merge, a GitHub webhook, concurrent delivery, or a bounded reconciliation sweep, Paid SHALL converge to the same run identity; an invalid mapping, unavailable authority, pause, absent lineage, current result, or unconfirmed live target SHALL produce an inspectable no-run reason. The admission row and its execution job SHALL persist atomically, so a failed job enqueue SHALL NOT strand a queued identity against re-observation.
  *Test:* `spec/services/closeout_verifications/admit_spec.rb`, `spec/requests/api/github_webhooks_spec.rb`, `spec/jobs/closeout_verification_reconciliation_sweep_job_spec.rb`, `spec/temporal/activities/fetch_issues_activity_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-011** — When an admitted merged-revision `closeout_verification` run is claimed, Paid SHALL recheck its reviewed mapping, pinned merged target, automatic release policy, pause state, and budget before executing only the reviewed recipe through `TechnicalPrerequisites::ValidateExecution` in its isolated environment. It SHALL defer the queued identity when pause, hard-stop budget, assessment staleness, or an unexpected pre-execution exception is recoverable through re-observation, while pinned-target divergence, policy revocation, mapping or recipe mismatch remain terminal stale outcomes. It SHALL persist bounded evidence identifying the source issue, criterion, source PR, merged SHA, recipe version, environment, command result, artifacts, and terminal outcome. The persisted environment SHALL retain the provisioned container identity and host after cleanup clears active resource references, and the closeout receipt SHALL include the final cleanup verdict, including cancellation. A missing run row during identity refresh SHALL NOT skip in-memory MCP or tool-sidecar and environment cleanup or attempt run-bound reference, ledger, log, or evidence writes; every run-bound log write SHALL also tolerate concurrent deletion so it cannot interrupt command execution or resource teardown. The claim SHALL atomically move exactly one delivery from queued to running, so a duplicate delivery SHALL not reclaim a running attempt and a replay SHALL not execute a terminal attempt, and unavailable, cancelled, stale, timeout, setup, and cleanup outcomes SHALL remain distinguishable from a pass.
  *Test:* `spec/jobs/closeout_verification_job_spec.rb`, `spec/services/technical_prerequisites/validate_execution_spec.rb`, `spec/services/containers/provision_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-012** — When an authorized trusted environment signal identifies a target revision, Paid SHALL automatically admit each eligible reviewed `live_environment` mapping into the closeout-verification lifecycle, deduplicated by issue, criterion, check version, environment class, and target revision plus an explicitly reviewed bounded retry generation; duplicate delivery and periodic reconciliation bounded by project and mapping pages SHALL converge. Immediately before collection it SHALL reject a different goal or non-synthetic run and recheck active and unpaused authority, budget, policy, the actual environment class, signal and mapping; run only the allowlisted trusted measurement; attach the scoped attempt and bounded immutable result/timing snapshot to the matching run; and submit current terminal evidence to the bounded audit path. The primary audit packet SHALL bind live receipts without requiring a merged PR, invalidate currentness/source revision when the signal or measurement snapshot changes, and mark truncated values incomplete. A signal changed during collection SHALL leave stale historical evidence. A merge alone, an absent or stale signal, an unavailable or failed check, or a tenant or authorization mismatch SHALL not attest a criterion or unrelated criteria.
  *Test:* `spec/services/closeout_verifications/admit_live_target_spec.rb`, `spec/jobs/closeout_verification_job_live_target_spec.rb`, `spec/jobs/live_target_closeout_verification_sweep_job_spec.rb`, `spec/services/closeout_verifications/evidence_live_target_spec.rb`, `spec/jobs/closeout_verification_job_live_acceptance_spec.rb`, `spec/services/llm/analyze_partial_closeout_spec.rb`.

- [x] **STAGED-CLOSEOUT-ADOPTION-013** — When explicit or delegated issue closure is requested for a current assessed criterion with a reviewed merged-revision or live-environment mapping, Paid SHALL require complete, current successful evidence matching the latest reviewed mapping before external closure, rechecking at mutation and reconciliation. Missing, stale-target, expired, failed, unavailable, revoked or truncated/omitted evidence SHALL keep the issue open with its criterion and supported next action even if a new semantic assessment says satisfied. Successful execution alone SHALL NOT satisfy semantic acceptance or delegate closure authority. The shared source-reference disposition SHALL retain Tracks for an unverified required stage while preserving existing head, verification-revision and citation guards, and SHALL NOT rewrite a merged PR body. A current audit SHALL NOT omit a required mapping bound to unchanged intent. Existing unmapped legacy closeout behavior SHALL remain subject to its existing acceptance and policy gates.
  *Test:* `spec/services/issues/auto_resolve_closeout_staged_spec.rb`.
  *Issue:* #5078.

- [x] **STAGED-CLOSEOUT-ADOPTION-016** — While a source issue is explicitly paused, Paid SHALL admit no new staged verification or retry and SHALL defer an already queued verification without consuming its attempt identity or collecting evidence. Progress SHALL identify the source unpause action. After an authorized unpause, the same queued attempt MAY execute under the ordinary authority, mapping, target and budget guards.
  *Test:* `spec/services/closeout_verifications/retry_policy_lifecycle_spec.rb`, `spec/jobs/closeout_verification_job_spec.rb`, `spec/services/inbox/staged_closeout_progress_spec.rb`.
  *Issue:* #5078.

- [x] **STAGED-CLOSEOUT-ADOPTION-014** — While a reviewed postmerge or live criterion is pending, the existing closeout/progress surfaces SHALL show its run state, criterion, target revision and environment, evidence freshness, separate audit outcome and factual issue-closure state with the current supported waiting or operator action. Detail reads SHALL be read-only, the structured agent progress projection SHALL carry the same facts, and ordinary queued or running verification SHALL NOT create human Action Required work.
  *Test:* `spec/services/inbox/staged_closeout_progress_spec.rb`, `spec/requests/projects/staged_closeout_progress_spec.rb`, `spec/system/staged_closeout_progress_spec.rb`.
  *Issue:* #5078.

- [x] **STAGED-CLOSEOUT-ADOPTION-015** — For a legacy reviewed retry policy, Paid SHALL retain the existing combined total-attempt allowance after a failed or expired verification. It SHALL admit a uniquely identified generation after a bounded backoff, preserve old receipts and timestamps, converge concurrent observations, stop on cancellation or exhausted allowance, and recover missed retry observations with a bounded sweep. The sweep SHALL reconcile an observed mapping identity without repeatedly re-admitting sibling mappings, and a queued identity SHALL have at most one unfinished effective delivery while a finished or lost delivery remains recoverable without a new generation. Empty retry policy SHALL permit one attempt. A current complete terminal staged observation MAY lift only the recent-PR-sync guard for report-only acceptance audits, never ordinary coding. An audit whose admission predates the current observation SHALL NOT close from its obsolete scope; unchanged intent and policy MAY obtain a new bounded normal audit without altering the original. Closed source issues SHALL admit no new verification or automatic audit. Progress SHALL expose the attempt allowance, retry wait or operator action without a create_pr loop.
  *Test:* `spec/services/closeout_verifications/admit_spec.rb`, `spec/services/closeout_verifications/retry_policy_lifecycle_spec.rb`, `spec/services/issues/auto_resolve_closeout_staged_retry_spec.rb`.
  *Issue:* #5078.

- [x] **STAGED-CLOSEOUT-ADOPTION-020** — When a newly reviewed mapping declares a bounded renewal policy, Paid SHALL distinguish version-bound immutable delivered-code evidence from time-bound evidence, retain the recorded source revision, criterion, recipe, environment, and receipt-integrity bindings, and admit at most the reviewed number of expired successful-observation renewals after backoff. Failed checks, including a failed renewal, SHALL consume only the bounded failed-check allowance. A changed or unrecorded binding, mutated artifact, cancellation, failed cleanup, revoked mapping, ordinary authority gate, or exhausted allowance SHALL prevent renewal and retain the full historical receipt sequence. Existing mapping revisions SHALL retain their legacy policy unless explicitly replaced.
  *Test:* `spec/services/closeout_verifications/retry_policy_spec.rb`, `spec/services/closeout_verifications/admit_live_target_spec.rb`, `spec/services/closeout_verifications/evidence_spec.rb`, `spec/services/inbox/staged_closeout_progress_spec.rb`.
  *Issue:* #6051.

- [ ] **STAGED-CLOSEOUT-ADOPTION-021** — When an authorized reviewer proposes a repeatable technical check through an approval surface without an explicit retry policy, Paid SHALL show and persist two total failed-check attempts, one successful-evidence renewal, the reviewed typed transient outcomes, and the existing three-generation ceiling. It SHALL preserve explicit stricter policy choices and require diagnosis for an unclassified command failure. When that reviewer amends a current one-shot mapping's policy, Paid SHALL preview eligibility, remaining allowance and the historical admission identity counted without recording the amendment, preserve its mapping revision, original attempts and receipts, and carry its spent generations and failure counts into the amended policy without invalidating otherwise current evidence. A time-bound receipt without recorded integrity SHALL remain usable but SHALL NOT be renewed. It SHALL reapply the existing criterion, target, cancellation, hold, cleanup, authority, cost, backoff and concurrency checks before admission.
  *Test:* `spec/services/closeout_verifications/retry_policy_spec.rb`, `spec/services/closeout_verifications/evidence_spec.rb`, `spec/requests/projects/staged_closeout_adoptions_spec.rb`, `spec/requests/api/v1/staged_closeout_adoptions_spec.rb`.
  *Issue:* #6531.

- [x] **STAGED-CLOSEOUT-ADOPTION-019** — Before a queued merged-revision verification starts native execution, Paid SHALL serialize its claim with ordinary queue admission, pass the shared hardware, infrastructure and spend gates for its compatible selected host, and reserve that host through the existing running AgentRun. Denial or a busy scheduler SHALL retain the queued attempt and an inspectable deferral reason without executing or consuming a new generation. Bounded periodic reconciliation SHALL reobserve queued attempts even with a one-attempt policy. Execution SHALL use the admitted host; live read-only measurements SHALL retain their existing execution path.
  *Test:* `spec/services/closeout_verifications/execute_spec.rb`, `spec/services/closeout_verifications/retry_policy_lifecycle_spec.rb`.

- [ ] **STAGED-CLOSEOUT-ADOPTION-020** — When a newly reviewed mapping declares a bounded renewal policy, Paid SHALL distinguish version-bound immutable delivered-code evidence from time-bound evidence, retain and revalidate the recorded source revision, criterion, recipe, actual runtime image, toolchain/dependency manifest, required auxiliary inputs, tenant/project-owned build provenance, environment, and receipt-integrity bindings, and admit at most the reviewed number of expired successful-observation renewals after backoff. Failed checks, including a failed renewal and a timeout, SHALL consume only the bounded failed-check allowance. A changed or unrecorded binding, mutated artifact, cancellation, failed cleanup, revoked mapping, ordinary authority gate, or exhausted allowance SHALL prevent renewal and retain the full historical receipt sequence. Existing mapping revisions SHALL retain their legacy policy unless explicitly replaced.
  MCP declarations and sidecar inputs SHALL be explicitly recorded; missing or
  unsupported MCP identities SHALL NOT be interpreted as an auxiliary-free
  environment, even when the command passes and the receipt digest matches.
  Current service and enabled MCP requirements SHALL be revalidated outside
  the query cache at capture and projection. Unsupported requirements added
  after an observation SHALL prevent immutable currentness without modifying
  its receipt. Disabled definitions and other projects SHALL not invalidate it;
  batched history projection SHALL avoid per-result configuration queries.
  *Test:* `spec/services/closeout_verifications/retry_policy_spec.rb`, `spec/services/closeout_verifications/retry_policy_lifecycle_spec.rb`.
  *Issue:* #6051.

  New failure recovery SHALL require an explicitly reviewed list of typed
  retryable infrastructure/measurement outcomes, defaulting to none. A
  nonzero native command result SHALL require diagnosis and SHALL NOT become
  automatic retry eligibility by parsing its text. A recorded setup action
  SHALL retain a responsible repair stop and verifiable release condition;
  unused budget alone SHALL NOT release it. Version-bound and explicitly
  declared recovery policies SHALL use the separate counters, while existing
  total-attempt policies SHALL retain their original behavior.
  Native setup recovery SHALL recheck the existing capability contract before
  admitting a reviewed retry and retain that release observation on the new
  generation without modifying the old receipt. Known pre-provision absence
  of container/worktree resources SHALL NOT require a fabricated cleanup
  result; an owned resource or unknown cleanup SHALL still prevent admission.

  Timeout SHALL consume the failed-check allowance, and absent cleanup
  completion SHALL prevent renewal. Separate allowances SHALL preserve the
  existing three-generation ceiling per admission identity; an oversized
  declaration SHALL be rejected rather than capped. Missing earlier receipt
  history SHALL NOT permit a generation beyond that persisted ceiling.

  An authorized multi-criterion mapping replacement SHALL validate every
  explicitly reviewed entry against the actual current assessment, recipe,
  scope and bounded policy under the project lock before retiring any old
  revision. A duplicate criterion, invalid entry or stale assessment SHALL
  reject the entire batch without changing mapping or run history. Review
  SHALL NOT create a run or fabricate assessment currentness after its own
  evidence change. The existing authorized mapping API SHALL support this
  atomic review without broadening tenant or project authority.
  *Test:* `spec/requests/api/v1/staged_closeout_adoptions_spec.rb`.

  Before an incompatible software rollback, acceptance enrollment SHALL be
  withdrawn and claimed work/cleanup allowed to finish. Withdrawn enrollment
  SHALL prevent renewal admission and queued native execution without
  rewriting prior receipts, allowances or mapping revisions. Re-enabling
  compatible qualified code SHALL retain the same spent-attempt history.
  Native and live observation admission/claim boundaries SHALL revalidate
  persisted enrollment after another request changes it, independently of
  cached project associations.
  The prepared verification producer and terminal receipt consumer SHALL
  preserve the same verified immutable-input contract through execution,
  cleanup and aged projection. Explicit empty typed tool identity, endpoint
  and container collections SHALL represent no auxiliary input; a missing
  collection, malformed scalar or unrecorded nonempty input SHALL
  remain unavailable.
  *Test:* `spec/integration/closeout_verifications/execute_prepared_input_handoff_spec.rb`.
  This contract SHALL NOT authorize automatic runtime rollback or cancellation.
  *Test:* `spec/services/closeout_verifications/admit_spec.rb`,
  `spec/services/closeout_verifications/execute_spec.rb`.
