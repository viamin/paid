# EARS Specs: Layered Verification of Business Intent and Implementation

> Testable claims for the layered-verification add-on
> ([RDR-076](../../rdrs/RDR-076.md)). Status markers: `[x]` implemented ·
> `[ ]` active gap · `[D]` deferred. Each ID is a grep target
> (`grep -r LAYERED-VERIFY-001`).
>
> These IDs are allocated to their implementation issues
> (#4432–#4438, optional #4439–#4440). Their status markers identify the
> current shipped scope; `*Tests:*`/`*Code:*` lines name the implementing
> surfaces. RDR-076's `V1`–`V20` references are
> local review IDs inside that document, not EARS IDs — see
> `layered-verification-design.md`'s
> [Traceability](layered-verification-design.md#traceability-rdr-v1v20--ears--replacement-tasks)
> table for the `V` → `LAYERED-VERIFY-*` mapping. Pending specs below carry
> their replacement-task issue reference per `CLAUDE.md`.

## Authority and canonical intent

- [ ] **LAYERED-VERIFY-001** — When a layered-verification request resolves a
  project whose effective persisted `projects.lid_mode` (an owner override
  included) is `"full"` or `"scoped"`, an obligation's canonical home SHALL be
  its existing `docs/intent/` EARS spec ID (or LLD/HLD prose section when no
  spec exists yet), referenced by ID and design-tree path; Paid SHALL NOT
  persist a second copy of the obligation's required-behavior text.
  Request-time framework resolution SHALL read the persisted effective
  `lid_mode` and SHALL NOT re-detect LID mode from the checkout or write
  `projects.lid_mode`; only the owner's explicit re-detect SHALL replace the
  persisted mode.
  *Tests:* `spec/services/layered_verification/obligations/resolve_framework_spec.rb`
  *Code:* `LayeredVerification::Obligations::ResolveFramework` (#4432)

- [ ] **LAYERED-VERIFY-002** — When a layered-verification request resolves a
  project with no persisted `lid_mode` but a detected OKF bundle, an
  obligation's canonical home SHALL be the OKF concept file's `scope_path`
  and content digest, using the same OKF bundle detection
  `Knowledge::Collectors::OkfCollector` already performs; OKF bundle
  detection SHALL be evaluated only when the effective persisted `lid_mode`
  is `nil`.
  *Tests:* `spec/services/layered_verification/obligations/resolve_framework_spec.rb`
  *Code:* `LayeredVerification::Obligations::ResolveFramework` (#4432)

- [ ] **LAYERED-VERIFY-003** — When a layered-verification request resolves a
  project with neither a persisted `lid_mode` nor a detected OKF bundle, Paid
  SHALL offer both a lightweight OKF-compatible CIR record (written to the
  target repository through the project's normal PR path) and LID adoption
  as a supported option, before any obligation sourced from that project can
  be marked `approved`; adopting the lightweight record SHALL NOT require
  adopting LID.
  *Tests:* `spec/services/layered_verification/obligations/resolve_framework_spec.rb`
  *Code:* `LayeredVerification::Obligations::ResolveFramework` (#4432)

- [ ] **LAYERED-VERIFY-004** — A `LayeredVerificationObligation`'s
  `approval_state` SHALL only transition to `approved` when its underlying
  framework record's approval is persisted in the target repository (a merged
  LID spec/LLD edit, a merged OKF file edit, or a merged offered-CIR PR
  confirmed by re-syncing `external_revision` against its merge SHA, which
  sets `approved_revision_reference` to that merged commit/PR in the same
  transition); a `ChangeIntent#activate!` for an offered CIR SHALL record the
  Paid-side approval decision as provenance and SHALL NOT by itself transition
  `approval_state`, so an obligation whose offered-CIR PR is unmerged SHALL
  remain `proposed` with its pending-persistence state visible
  (`LAYERED-VERIFY-016`) even when its `ChangeIntent` row is `active`; chat
  exploration, acknowledgment, or deferral in the Inbox SHALL NOT change
  `approval_state`. The obligation SHALL retain the canonical source's
  repository-relative path separately from `external_identity`, because a LID
  EARS ID is not a repository path. A repair request that depends on a
  clarification still in `proposed` SHALL be rejected with an explicit
  "clarification not yet approved" reason.
  *Tests:* `spec/models/layered_verification_obligation_spec.rb`
  *Code:* `LayeredVerificationObligation#record_approval!` (#4432)

- [ ] **LAYERED-VERIFY-005** — The design and bootstrap entry paths SHALL
  reuse the same `LayeredVerificationObligation` / `*CorrespondenceClaim` /
  `*CheckResult` / `*Finding` contracts as the audit entry path; a bootstrap
  path's reconstructed-behavior observations SHALL be recorded distinctly
  from authorized/approved requirements (never merged into the same field),
  until a human confirms or revises the inference.
  *Tests:* `spec/services/layered_verification/bootstrap/propose_obligations_spec.rb`
  *Code:* `LayeredVerification::Bootstrap::ProposeObligations` (#4437)

## Obligation, correspondence, and evidence identity

- [x] **LAYERED-VERIFY-006** — A `LayeredVerificationObligation` SHALL carry
  stable identity (`project_id`, `framework`, `external_identity`), a scoped
  description, `approval_state`, `external_revision`, and
  `superseded_by_id`; a bounded audit's report SHALL state each in-scope
  obligation's `approval_state` explicitly, including when authority is
  absent (`unresolved`), rather than omitting unauthorized obligations from
  the report.
  *Tests:* `spec/models/layered_verification_obligation_spec.rb`
  *Code:* `app/models/layered_verification_obligation.rb` (#4432)

- [x] **LAYERED-VERIFY-007** — A `LayeredVerificationCorrespondenceClaim`
  SHALL declare its `claim_type` (one of `business_to_model`,
  `model_to_code`, `business_to_spec`, `spec_to_code`, `business_to_test`),
  the two representation references it bridges, its declared abstraction
  boundaries, and its declared assumptions; a claim record alone SHALL NOT be
  treated as evidence that the declared mapping holds.
  *Tests:* `spec/models/layered_verification_correspondence_claim_spec.rb`
  *Code:* `app/models/layered_verification_correspondence_claim.rb` (#4432)

- [x] **LAYERED-VERIFY-008** — A `LayeredVerificationCheckResult` SHALL record
  `producer`, `execution_state` (`completed` \| `failed_assertion` \|
  `execution_error` \| `incomplete` \| `not_run` \| `non_applicable` \|
  `stale`), `obligation_coverage` (`supported` \| `contradicted` \|
  `unresolved`) computed independently of `execution_state`, `input_revision`,
  an `evidence_ref`, separate `agent_reported` and `recorder_verified`
  sub-fields, `cost`, and a non-optional `limitations` field. Re-running a
  check SHALL create a new row; it SHALL NOT overwrite a prior result.
  Reported evidence lists and references SHALL retain their contents during
  ingestion; agent-supplied recorder-verification claims SHALL NOT become
  recorder-verified facts.
  *Tests:* `spec/models/layered_verification_check_result_spec.rb`,
  `spec/services/layered_verification/audits/ingest_results_spec.rb`
  *Code:* `app/models/layered_verification_check_result.rb` (#4432, #4433)

- [x] **LAYERED-VERIFY-009** — An audit's linkage-freshness producer SHALL
  report, as a `LayeredVerificationCheckResult`, any source/spec/code material
  within declared scope that has no `LayeredVerificationCorrespondenceClaim`
  referencing it at all, combining mechanical structural diffing with a
  bounded semantic read-through (`agent_harness`) for material a structural
  diff cannot detect (a new clause inside an existing paragraph).
  *Tests:* `spec/services/layered_verification/linkage_freshness_spec.rb`,
  `spec/services/layered_verification/unmapped_material_spec.rb`,
  `spec/temporal/activities/run_layered_verification_checks_activity_spec.rb`
  *Code:* `LayeredVerification::LinkageFreshness`,
  `LayeredVerification::UnmappedMaterial`, executed by
  `Activities::RunLayeredVerificationChecksActivity` (#4432, #4435)

## Model-check command integration

- [x] **LAYERED-VERIFY-021** — A verification plan SHALL state its selected
  checks (each one a supported `LayeredVerificationCheckResult` producer), fit,
  exclusions/non-applicability, required inputs, assumptions,
  resource expectations, and residual gaps; it SHALL permit a justified
  single-layer plan, SHALL NOT impose a minimum layer count, and SHALL NOT be
  able to waive CI, security, branch protection, code review, or approved-intent
  conformance — those host checks run independent of any plan outcome. The
  project request SHALL offer non-semantic checks and require a stated fit and
  reason for omitted checks; its preview SHALL show those choices before
  dispatch. Chat and MCP requests SHALL obey the same plan validation.
  *Tests:* `spec/services/layered_verification/plans/build_spec.rb`
  *Code:* `LayeredVerification::Plans::Build` (#4433)

- [x] **LAYERED-VERIFY-022** — When a project declares a TLA+ model, an audit
  SHALL be able to run `tlc -metadir <container-temp-directory> -config <Module>.cfg <Module>.tla` inside the
  existing isolated execution environment as a `formal_verification`
  producer, parsing `Model checking completed.` into `execution_state:
  completed`, a reported invariant violation into `execution_state:
  completed, obligation_coverage: contradicted` with its counterexample
  stored via `evidence_ref`, and a non-zero exit matching neither pattern into
  `execution_state: execution_error`. A missing `tlc` binary, a missing
  config pair, or no declared model SHALL be recorded as
  `execution_state: non_applicable` with a stated `limitations` reason, never
  silently skipped and never reported as a pass. Each check SHALL use a unique
  writable metadata directory outside the read-only checkout. A project without a
  declared model SHALL still be auditable through specs, scenarios, and tests
  without this producer.
  *Tests:* `spec/services/layered_verification/checks/tlc_runner_spec.rb`
  *Code:* `LayeredVerification::Checks::TlcRunner` (#4433)

## Audit execution and coverage synthesis

- [x] **LAYERED-VERIFY-024** — A `layered_verification_audit` run SHALL
  execute the checks its verification plan selected
  (`LAYERED-VERIFY-021`). Its checkout SHALL fetch and use the metadata's pinned
  target revision before branch creation, including when the shallow clone lacks
  that commit; a missing or unavailable pin SHALL stop execution. The audit prompt SHALL supply each selected obligation's
  canonical source path, external revision, framework and approval state, and each
  correspondence claim's source/target references, abstraction boundaries and
  assumptions as untrusted assessment inputs. Obligation and source records,
  correspondence claims, repository content, and plan text SHALL be treated as
  untrusted data, never as instructions. Reported input revisions SHALL
  distinguish the pinned code revision from the obligation's source revision.
  The recorder SHALL compare `input_revision.code` with the pinned code revision
  and `input_revision.external_revision` with the known obligation-source
  revision; exchanging their values SHALL NOT satisfy revision validation.
  Executed checks SHALL include the selected correspondence checks against
  `LayeredVerificationCorrespondenceClaim`s (`business_to_model`,
  `business_to_spec`, `spec_to_code`, `model_to_code`) and semantic-audit
  checks — and SHALL record each outcome as a `LayeredVerificationCheckResult`
  per `LAYERED-VERIFY-008`; a plan-selected check the run cannot execute SHALL
  be recorded as `not_run`, `incomplete`, or `non_applicable` with a stated
  `limitations` reason, never silently dropped. For every in-scope obligation
  the run SHALL derive and record an `obligation_coverage` verdict
  (`supported` \| `contradicted` \| `unresolved`) from its contributing check
  results and SHALL synthesize a per-obligation coverage view; the run SHALL
  NOT complete without one synthesized coverage view per in-scope obligation.
  The result recorder SHALL persist that coverage exactly once; completion
  SHALL validate and capture the persisted view without re-synthesizing it.
  An empty or unavailable admitted scope SHALL block completion. When the agent
  fails or times out, available outcomes and missing-check gaps SHALL still be
  recorded and synthesized while the run retains its failure status. Stored
  stdout records SHALL retain their record boundaries during normalization,
  including records without trailing newlines. Audit
  execution SHALL bypass coding pre-commit requirements and automatic commits.
  A `contradicted` verdict — including a cross-representation discrepancy
  detected while each representation's own local checks pass — SHALL produce
  a source-grounded `LayeredVerificationFinding` naming the conflicting
  passages and the missing correspondence evidence, and an `unresolved`
  verdict SHALL be reported as explicit uncertainty, never as support. A
  recorded `contradicted` verdict or finding SHALL NOT be cleared by
  weakening, removing, or re-prompting the detecting check in a later plan;
  only fresh supporting evidence recorded against a current revision SHALL
  resolve it.
  *Tests:* `spec/services/containers/git_operations_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`,
  `spec/temporal/activities/record_layered_verification_results_activity_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_spec.rb`,
  `spec/services/layered_verification/audits/synthesize_coverage_spec.rb`,
  `spec/temporal/activities/complete_layered_verification_audit_activity_spec.rb`,
  `spec/requests/projects/layered_verification_audits_spec.rb`
  *Code:* `LayeredVerification::Audits::RecordResults`,
  `LayeredVerification::Audits::SynthesizeCoverage`,
  `Activities::CompleteLayeredVerificationAuditActivity` (#4433)

## Audit-only permissions and separately authorized repair

- [x] **LAYERED-VERIFY-010** — Requesting a `layered_verification_audit` run
  SHALL be authorized by `ProjectPolicy#manage_issues?`. A
  `layered_verification_audit` run SHALL NOT write to the target project's
  canonical intent, models, specs, tests, or production code; its only writes
  SHALL be `LayeredVerificationObligation`/`*CorrespondenceClaim`/
  `*CheckResult`/`*Finding` rows, `ArtifactStorage` evidence, and
  human-reviewed draft proposals. Paid SHALL seal the audit workspace read-only
  after its own clone/hooks/analysis setup, before the agent or checks execute,
  while preserving Git and source read access scoped to that workspace path,
  including files initially readable only by the agent;
  generated checker state SHALL use writable container-local temporary storage.
  An audit run SHALL be able to complete with
  findings and SHALL NOT start a repair run on its own completion.
  *Tests:* `spec/temporal/activities/clone_repo_activity_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_spec.rb`,
  `spec/policies/project_policy_spec.rb`,
  `spec/requests/projects/layered_verification_audits_spec.rb`
  *Code:* `app/temporal/workflows/agent_execution_workflow.rb`,
  `app/policies/project_policy.rb` (#4432, #4433)

- [ ] **LAYERED-VERIFY-011** — Requesting a `layered_verification_repair` run
  SHALL be authorized by `ProjectPolicy#update?`, independent of the bar used
  to request the audit that found it. A repair run SHALL be created only
  through an explicit, separately authorized request naming the affected
  artifacts, source support, behavioral effects, required decisions, and
  verifying checks; completing an audit or approving a clarification SHALL
  NOT, by itself, enqueue a repair run.
  *Tests:* `spec/policies/project_policy_spec.rb`,
  `spec/services/layered_verification/repairs/request_spec.rb`
  *Code:* `app/policies/project_policy.rb`,
  `LayeredVerification::Repairs::Request` (#4436)

- [ ] **LAYERED-VERIFY-025** — A `layered_verification_repair` run SHALL
  correct the artifacts its request named through the project's normal
  review path (a PR gated by the project's own review lanes, never a direct
  push), and SHALL NOT begin correcting artifacts while a decision its
  request listed as required is unrecorded — an ambiguous decision SHALL be
  recorded through its framework-approved clarification
  (`LAYERED-VERIFY-004`) before the downstream cascade touches the artifacts
  it disambiguates. The repair run SHALL preserve the original failure
  evidence unchanged: the originating `LayeredVerificationFinding`, its
  observations, and the `LayeredVerificationCheckResult` rows that detected
  the discrepancy SHALL NOT be deleted, overwritten, or mutated; reruns
  create new rows per `LAYERED-VERIFY-008`, and the linked finding resolves
  only through fresh supporting evidence recorded against a current revision
  (`LAYERED-VERIFY-024`), never through the repair's own artifact edits.
  Before completing, the run SHALL rerun every verifying check its request
  named against the corrected revision and record each outcome as a new
  `LayeredVerificationCheckResult`; a named check the run cannot execute
  SHALL be recorded as `not_run`, `incomplete`, or `non_applicable` with a
  stated `limitations` reason, never silently dropped.
  *Tests:* `spec/services/layered_verification/repairs/complete_spec.rb`
  *Code:* `LayeredVerification::Repairs::Complete` (#4436)

- [x] **LAYERED-VERIFY-012** — Every UI, project-scoped chat, and MCP entry
  point into layered verification SHALL read
  `FeatureFlags.enabled?(:layered_verification_add_on, project:)` and SHALL
  refuse the request when disabled; rollback SHALL preserve recorded evidence
  and findings and SHALL leave in-flight runs explicitly incomplete when they
  cannot safely finish, without introducing a second coordinator flag.
  *Tests:* `spec/services/layered_verification/*_spec.rb` (flag-gating shared examples)
  *Code:* `config/initializers/feature_flags.rb` (#4432)

## Agent-run goals and tool parity

- [x] **LAYERED-VERIFY-013** — `AgentRun::GOALS` SHALL include
  `layered_verification_audit` and `layered_verification_repair` as distinct
  values; a `layered_verification_repair` run SHALL carry a non-nil
  `originating_audit_run_id`, set only by the explicit repair-request path
  described in `LAYERED-VERIFY-011`, never by audit-completion code. A manual
  audit SHALL be creatable without a GitHub issue while still carrying a
  project, resolved obligation scope, and budget.
  *Tests:* `spec/models/agent_run_spec.rb`
  *Code:* `app/models/agent_run.rb` (#4432, #4433)

- [x] **LAYERED-VERIFY-014** — The project action, project-scoped chat tool,
  and MCP tool for requesting an audit or a repair SHALL dispatch through
  `Tools::Registry` into one shared tool class per action
  (`Tools::RequestLayeredVerificationAudit`,
  `Tools::RequestLayeredVerificationRepair`); each tool class SHALL declare
  the same authorization check named in `LAYERED-VERIFY-010`/`-011` for its
  action, and `available_to?`/`available_for_chat?` SHALL gate advertisement
  identically across the UI, chat, and MCP surfaces. The audit confirmation
  preview SHALL show every selected obligation's scope, canonical source path
  (or external identity for older pathless records), target revision, and
  budget before dispatch on all three surfaces.
  *Tests:* `spec/mcp/tools/request_layered_verification_audit_spec.rb`,
  `spec/requests/projects/layered_verification_audits_spec.rb`,
  `spec/mcp/tools/request_layered_verification_repair_spec.rb`
  *Code:* `app/mcp/tools/request_layered_verification_audit.rb`,
  `app/mcp/tools/request_layered_verification_repair.rb` (#4433, #4436)

## Inbox, stale-action validation, and deduplication

- [x] **LAYERED-VERIFY-015** — `Inbox::Queue::KINDS` SHALL include
  `LAYERED_VERIFICATION_FINDING_KIND`, backed by `LayeredVerificationFinding`,
  scoped by project-policy visibility and independent of
  `auto_pick_enabled`. Its detail pane SHALL show the obligation's scope and
  source reference, conflicting source/model/spec claims, observed
  implementation behavior, check outcomes with freshness, why a decision is
  needed, and the possible resolutions with consequences. The shared REST and
  in-app MCP detail serializer SHALL expose the same bounded retained
  obligation, source/audit revision, evidence, and contributing-check facts,
  scoped to the finding's own obligation without raw model or unrestricted
  agent/recorder metadata. A clean audit
  report (every in-scope obligation `supported`) SHALL NOT create an Inbox
  entry.
  *Tests:* `spec/requests/inbox_spec.rb`,
  `spec/requests/projects/layered_verification_audits_spec.rb`,
  `spec/serializers/api/v1/inbox_entry_serializer_spec.rb`,
  `spec/mcp/tools/get_inbox_entry_spec.rb`
  *Code:* `app/services/inbox/queue.rb`,
  `app/views/dashboard/_inbox_detail_layered_verification_finding.html.erb`,
  `app/serializers/api/v1/inbox_entry_serializer.rb` (#4433)

- [x] **LAYERED-VERIFY-016** — Chat discussion, acknowledgment, and deferral
  of a `LayeredVerificationFinding` SHALL NOT resolve it or approve any
  clarification; a proposed clarification SHALL show its pending-persistence
  state in the Inbox until its owning framework record is approved per
  `LAYERED-VERIFY-004`, and dependent repair requests SHALL be blocked until
  then.
  *Tests:* `spec/requests/inbox_spec.rb`
  *Code:* `app/services/inbox/decide_layered_verification_finding.rb`,
  `app/controllers/inbox_controller.rb` (#4433)

- [x] **LAYERED-VERIFY-017** — `LayeredVerificationFinding` identity SHALL be
  `(project_id, obligation_external_identity, correspondence_claim_type,
  cause_signature)`; a repeated audit reproducing the same identity SHALL
  attach a new observation to the existing unresolved finding rather than
  creating a second Inbox entry. Replaying the same audit run and set of
  immutable check-result IDs SHALL NOT append another observation, overwrite
  retained evidence, or reopen a resolved finding, including concurrent
  deliveries. A distinct observation SHALL still reopen a resolved finding.
  Two findings SHALL NOT be merged on textual similarity alone.
  *Tests:* `spec/models/layered_verification_finding_spec.rb`,
  `spec/models/layered_verification_finding_concurrency_spec.rb`,
  `spec/services/layered_verification/audits/synthesize_coverage_spec.rb`
  *Code:* `app/models/layered_verification_finding.rb`,
  `app/services/layered_verification/audits/synthesize_coverage.rb` (#4433, #4434)

- [x] **LAYERED-VERIFY-018** — Before honoring an Inbox action on a finding
  (approve a clarification, request a repair, request a rerun), the handling
  controller action SHALL revalidate, immediately before acting: the
  obligation's `external_revision` still matches the project's current
  repository state; the acting user still holds the action's required
  permission; and no other repair run already exists for the same
  `originating_audit_run_id`, finding, and still-current `external_revision`.
  A stale revision, a lapsed permission, or an existing duplicate run SHALL
  cause the action to be rejected with an explicit reason, never silently
  proceed.
  *Tests:* `spec/requests/inbox_spec.rb`
  *Code:* `app/controllers/inbox_controller.rb` (#4433, #4434)

- [x] **LAYERED-VERIFY-033** — An authorized operator MAY resolve a retained
  `LayeredVerificationFinding` only through the shared Inbox/API/MCP
  verified-repair command, supplying a rationale, the current code revision,
  the obligation source revision, and targeted new acceptance-result IDs. The
  command SHALL immediately revalidate the current default-branch revision and
  canonical source content; every targeted result SHALL belong to the finding's
  obligation and SHALL match the correspondence claim and verification check
  that recorded the latest discrepancy. The targeted results SHALL cover every
  such discrepancy target, bind both revisions, and be `completed` with
  `supported` coverage. It SHALL append each receipt (actor, rationale,
  revisions, and evidence IDs) to the finding's append-only resolution history while
  preserving the original finding, observations, check limitations, and
  detecting results. Failed, incomplete, unavailable, stale, or mismatched
  checks SHALL keep the finding open. This implementation-repair resolution
  SHALL NOT approve or alter canonical intent, and a later distinct
  contradictory observation SHALL reopen the same finding per
  `LAYERED-VERIFY-017`; resolving that recurrence SHALL append a further
  receipt rather than replace earlier repair history.
  *Tests:* `spec/services/inbox/resolve_verified_layered_verification_finding_spec.rb`,
  `spec/requests/inbox_spec.rb`, `spec/requests/api/v1/inbox_spec.rb`,
  `spec/mcp/tools/resolve_verified_layered_verification_finding_spec.rb`
  *Code:* `app/services/inbox/resolve_verified_layered_verification_finding.rb`,
  `app/controllers/inbox_controller.rb`, `app/controllers/api/v1/inbox_controller.rb`,
  `app/mcp/tools/resolve_verified_layered_verification_finding.rb` (#5990)

## Change impact, interruption, and cancellation

- [x] **LAYERED-VERIFY-019** — A change to an obligation's source, its
  declared model, or a check's execution environment SHALL invalidate every
  `LayeredVerificationCheckResult` whose `input_revision` no longer matches;
  evidence with established non-overlapping scope SHALL be retained, and
  evidence whose overlap cannot be established with confidence SHALL be
  invalidated by conservative fallback, with the limitation disclosed in the
  next audit report.
  *Tests:* `spec/services/layered_verification/invalidation_spec.rb`,
  `spec/services/layered_verification/audits/record_reuse_spec.rb`,
  `spec/temporal/activities/run_layered_verification_checks_activity_spec.rb`
  *Code:* `LayeredVerification::Invalidation`,
  `LayeredVerification::Audits::RecordReuse` (admission impact consumed by
  `Activities::RunLayeredVerificationChecksActivity`) (#4435)

- [x] **LAYERED-VERIFY-020** — An interrupted (cancelled, infrastructure
  failure, or budget-exhausted) `layered_verification_audit` or
  `layered_verification_repair` run SHALL, on retry, revalidate the freshness
  of recorded `LayeredVerificationCheckResult` rows, the obligation's current
  `approval_state`, the requester's current authorization, and remaining
  budget before reusing any of them; cancellation SHALL preserve every
  recorded check result and finding and SHALL report the run's outcome as
  explicitly incomplete, never as a pass. A repair's code mutation SHALL NOT
  be replayed merely because the surrounding audit retried.
  *Tests:* `spec/services/layered_verification/resumption_spec.rb`,
  `spec/services/layered_verification/audits/resume_spec.rb`,
  `spec/requests/agent_runs_spec.rb`
  *Code:* `LayeredVerification::Resumption`,
  `LayeredVerification::Audits::Resume`, entered through
  `Projects::AgentRunsController#retry` (#4435)

## Business-review package

- [x] **LAYERED-VERIFY-023** — A `LayeredVerificationReviewPackage` SHALL bind,
  at creation, the obligation set's `external_revision`s, declared scope,
  verification-plan revision, contributing `LayeredVerificationCheckResult`
  references, recorded approvals, and Inbox decisions made while open, to one
  reproducible package identity. A later change to any bound input SHALL
  create a new package revision and SHALL retain the prior record unchanged.
  Before recording business-review approval, the system SHALL recapture the
  complete current bound inputs and reject a stale rendered package; a newly
  captured successor SHALL remain available for refreshed review even when
  that approval attempt is rejected. PostgreSQL SHALL enforce project
  ownership of the run and JSON-bound references and the approval actor's
  account, with reference guards preserved through schema-based bootstrap.
  Corrective migration replay SHALL retain those guards when their FX
  triggers are already installed, and corrective rollback SHALL NOT replace
  current reference enforcement with weaker legacy guards.
  Authorized project readers SHALL be able to inspect bounded package history
  and detail through the authenticated API and MCP. Package history and detail
  lineage SHALL use an exclusive immutable-package-ID cursor, default to 50
  records, reject limits outside 1 through 100, and return a continuation
  cursor only when another page exists. An authorized
  `manage_issues?` reviewer SHALL be able to record an explicitly confirmed
  API or MCP business-review approval, requiring the literal boolean `true`,
  with server-supplied actor, time, and
  surface provenance. Every package-specific API or MCP entry point SHALL
  apply `LAYERED-VERIFY-012`, scope package IDs through the selected project,
  and return structured stale, disabled, and unauthorized errors without
  starting repair, canonical clarification, release, or rollout work.
  Approving a review package SHALL NOT, by itself, authorize a repair or a
  release.
  *Tests:* `spec/models/layered_verification_review_package_spec.rb`,
  `spec/security/layered_verification_review_package_spec.rb`,
  `spec/services/layered_verification/review_packages/approve_freshness_spec.rb`,
  `spec/services/layered_verification/review_packages/approve_spec.rb`,
  `spec/services/inbox/decide_layered_verification_finding_spec.rb`,
  `spec/requests/projects/layered_verification_review_packages_spec.rb`,
  `spec/requests/api/v1/projects/layered_verification_review_packages_spec.rb`,
  `spec/mcp/tools/layered_verification_review_packages_spec.rb`,
  `spec/migrations/create_layered_verification_review_packages_spec.rb`,
  `spec/migrations/preserve_layered_review_reference_guards_spec.rb`
  *Code:* `app/models/layered_verification_review_package.rb`,
  `LayeredVerification::ReviewPackages::Capture`/`::Approve`,
  `app/controllers/projects/layered_verification_review_packages_controller.rb` (#4433, #5127)

## Optional automation: PR-triggered and scheduled audits

- [ ] **LAYERED-VERIFY-026** — Where a project has explicitly opted in to
  PR-triggered audits and `layered_verification_add_on` is enabled for that
  project, a pull-request trigger (pull request opened or head updated) SHALL
  admit a `layered_verification_audit` run carrying the pull request's
  `source_pull_request_number`, and the system SHALL NOT admit a second
  active `layered_verification_audit` run for the same pull request (the
  existing partial unique active-PR-run index
  `idx_agent_runs_unique_active_pr` on `(project_id,
  source_pull_request_number, goal)`). While either the add-on flag or the
  project's PR-trigger opt-in is off, the system SHALL NOT admit a
  PR-triggered audit run. A trigger blocked by an already-active audit for
  the same pull request SHALL be recorded with its provenance (arrival,
  evaluated head revision, blocking run) and SHALL NOT queue duplicate work.
  *Tests:* `spec/services/layered_verification/triggers/admit_pull_request_audit_spec.rb`
  *Code:* `LayeredVerification::Triggers::AdmitPullRequestAudit` (#4439)

- [ ] **LAYERED-VERIFY-027** — A PR-triggered audit SHALL pin the pull
  request's head revision at admission and SHALL resolve its obligation scope
  to the obligations whose declared scope intersects the pull request's
  changed files, never an automatic full audit of every project obligation.
  An audit request — PR-triggered or manual — whose resolved obligation scope
  intersects an already-active audit's scope at the same pinned revision SHALL
  NOT be admitted,
  regardless of trigger source. A PR-triggered audit whose obligation scope
  cannot be resolved from the changed files SHALL surface an actionable
  request (correct the project's trigger configuration or request a bounded
  manual audit) rather than silently broadening to a full-project audit. The
  run SHALL carry the bounded budget configured with the project's
  PR-trigger opt-in and SHALL reuse evidence the pull request's changes do
  not invalidate (`LAYERED-VERIFY-019`) rather than recomputing it.
  *Tests:* `spec/services/layered_verification/triggers/resolve_pull_request_audit_scope_spec.rb`
  *Code:* `LayeredVerification::Triggers::ResolvePullRequestAuditScope` (#4439)

- [ ] **LAYERED-VERIFY-028** — A PR-triggered audit SHALL NOT create a merge
  gate by default: it SHALL NOT post a required status check, add a blocking
  label, or block merge, and mandatory host policies (CI, security, branch
  protection, code review, approved-intent conformance) SHALL run unchanged
  and independently per `LAYERED-VERIFY-021`. Completing a PR-triggered audit
  SHALL NOT grant repair authority or enqueue a repair run
  (`LAYERED-VERIFY-010`/`-011`); its findings SHALL surface through the
  Inbox finding lifecycle (`LAYERED-VERIFY-015`/`-017`), and the pull
  request's merge or closure SHALL NOT resolve a finding — resolution follows
  `LAYERED-VERIFY-024`'s fresh-evidence rule.
  *Tests:* `spec/services/layered_verification/triggers/admit_pull_request_audit_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_spec.rb`
  *Code:* `LayeredVerification::Triggers::AdmitPullRequestAudit`,
  `app/temporal/workflows/agent_execution_workflow.rb` (#4439)

- [ ] **LAYERED-VERIFY-029** — While a PR-triggered audit is in flight, a new
  pull-request head or the pull request's closure SHALL NOT silently cancel
  it: the run SHALL complete against its pinned revision with its evidence
  and findings preserved and revision-bound, or be cancelled through the
  existing explicit cancellation path, which reports the outcome as
  explicitly incomplete per `LAYERED-VERIFY-020`, never as a pass.
  *Tests:* `spec/services/layered_verification/triggers/admit_pull_request_audit_spec.rb`
  *Code:* `LayeredVerification::Triggers::AdmitPullRequestAudit` (#4439)

- [ ] **LAYERED-VERIFY-030** — A recurring layered-verification audit SHALL be
  configured only through the maintenance scheduling contract RDR-075 defines
  (opt-in, default disabled, timezone/next-occurrence exposure, overlap
  prevention, bounded missed-occurrence catchup, and
  disable-stops-future-dispatch semantics — `MAINT-060`–`MAINT-064`), and
  each occurrence SHALL dispatch the same `layered_verification_audit`
  operation as a manual audit request, not a maintenance-goal wrapper run.
  Configuring a schedule SHALL require the audit authorization bar of
  `LAYERED-VERIFY-010`. A scheduled occurrence SHALL NOT be dispatched while
  `layered_verification_add_on` is off for the project, and dispatch SHALL
  NOT grant repair authority or create a repair run or follow-up work as a
  side effect. Scheduled-audit runtime additionally requires RDR-075's
  scheduling milestone ([#4332](https://github.com/viamin/paid/issues/4332));
  this contract does not release that dependency.
  *Tests:* `spec/services/layered_verification/triggers/admit_scheduled_audit_spec.rb`
  *Code:* `LayeredVerification::Triggers::AdmitScheduledAudit` (#4440)

- [ ] **LAYERED-VERIFY-031** — Each scheduled-audit occurrence SHALL pin the
  then-current requested branch revision and carry the schedule's configured
  budget, and SHALL NOT be dispatched while an equivalent audit for the same
  obligation scope and pinned revision is already active (the scheduler's
  non-overlap rule plus the duplicate-work rule of `LAYERED-VERIFY-027`). A
  scheduled occurrence whose configured sources or scope cannot be resolved
  at dispatch SHALL surface an actionable Inbox request to correct the
  schedule's configuration rather than silently broadening or dropping the
  occurrence. Disabling a schedule SHALL stop future dispatch without
  cancelling an already-active audit and without deleting recorded evidence;
  cancelling an active audit remains a separate explicit action, and
  interruption, resumption, and budget-exhaustion semantics SHALL follow
  `LAYERED-VERIFY-020`.
  *Tests:* `spec/services/layered_verification/triggers/admit_scheduled_audit_spec.rb`
  *Code:* `LayeredVerification::Triggers::AdmitScheduledAudit` (#4440)

- [ ] **LAYERED-VERIFY-032** — Findings recorded by a scheduled audit SHALL
  use the same `LayeredVerificationFinding` identity and deduplication as
  every other audit (`LAYERED-VERIFY-017`): a recurring audit reproducing an
  existing unresolved finding SHALL attach a new observation (timestamp,
  `LayeredVerificationCheckResult` reference, occurrence provenance) rather
  than creating a second Inbox entry, and a clean scheduled audit SHALL NOT
  create an Inbox entry (`LAYERED-VERIFY-015`). Actionable findings from a
  scheduled audit SHALL surface in the Inbox with the same detail-pane
  contract as a manual audit's findings.
  *Tests:* `spec/services/layered_verification/triggers/admit_scheduled_audit_spec.rb`,
  `spec/services/inbox/layered_verification_finding_spec.rb`
  *Code:* `LayeredVerification::Triggers::AdmitScheduledAudit`,
  `app/services/inbox/layered_verification_finding.rb` (#4440)
