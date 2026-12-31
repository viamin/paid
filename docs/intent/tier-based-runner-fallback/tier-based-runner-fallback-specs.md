# EARS Specs: Tier-Based Runner Fallback

> Testable claims for tier-scoped fallback and resolved-model attempt logging.
> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.

- [x] **RUNNER-FALLBACK-017** — When a managed credential lease is busy,
  execution SHALL retain credential locking, record temporary contention
  without a runner fault or provider-quota mutation, and try only normally
  eligible fallbacks. When the last candidate is busy, the existing run SHALL
  wait 30 seconds for normal in-place recovery and admission. Selected-only
  restrictions, execution-timeout precedence, substantive failure outcomes,
  and existing retry limits SHALL remain enforced. Cancellation or a guardrail
  pause during contention SHALL stop further fallback attempts and preserve
  the run's status.
  *Tests:* `spec/temporal/activities/run_agent_activity_spec.rb`,
  `spec/services/containers/provision_codex_managed_auth_2962_spec.rb`.
  *Code:* `Activities::RunAgentActivity`, `Containers::Provision`.

- [x] **RUNNER-FALLBACK-016** — When a run explicitly requests selected-only
  routing, the system SHALL require a saved runner, retain that runner when
  unavailable, and disable execution and rate-limit fallbacks, including
  run-associated text assessments. Explicit text-runner overrides SHALL match
  the saved runner; a missing selected runner SHALL fail before materializing
  any credential or executor. Provisioning
  SHALL consider only that runner and SHALL exclude subscription credentials
  for unselected runners or API-key selections. Remote subscription safety
  checks SHALL remain enforced. Runs without this selection SHALL preserve
  their existing fallback behavior.
  A missing selected runner SHALL fail closed rather than bind a replacement.
  Manual creation and retry SHALL expose this mode, and plain retries SHALL
  preserve it and explicit host placement unless the operator changes them.
  If the selected runner was deleted, a manual retry SHALL require an explicit
  replacement runner rather than resolving a default.
  *Tests:* `spec/jobs/process_run_queue_job_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`,
  `spec/services/containers/provision_spec.rb`, `spec/services/llm/request_spec.rb`.

- [x] **RUNNER-FALLBACK-001** — When a run has a requested model tier, the
  system SHALL treat that tier as the fallback compatibility contract and SHALL
  skip runners that cannot satisfy the tier instead of requiring every runner
  to match a single concrete model id, except that verified model/auth recovery
  may use another tier under RUNNER-FALLBACK-007.
  *Code:* `Activities::RunAgentActivity`, `Runners::ResolveTierModel`.

- [x] **RUNNER-FALLBACK-002** — When a runner attempt resolves a concrete model
  for the requested tier, the system SHALL record the resolved model/provider
  metadata on the attempt entry persisted in `agent_run.runners_attempted`
  and SHALL pass that model explicitly to preflight and execution, including
  subscription-authenticated runners. When a run has no model-selection record
  and the runner has an explicit mid-tier model, the system SHALL resolve and
  pass that model through the same compatibility checks and attempt logging,
  rejecting inactive models or models forbidden by project exclusion, required-model,
  or provider routing policies before execution.
  *Code:* `Activities::RunAgentActivity`, `Runners::ResolveTierModel`.

- [x] **RUNNER-FALLBACK-024** — When a run has an explicit per-run model
  request and a runner changes, each candidate SHALL revalidate the exact
  requested model under current connection, tenant, project and compatibility
  policy, bypassing the generic catalog-tier dispatch filter so a runner that
  can execute the pinned model is not dropped for lacking that model's tier
  configuration. An incompatible candidate SHALL fail before provider work and
  SHALL NOT probe replacements or change saved tier mappings after rejection.
  A successor run SHALL
  require its own explicit request.
  *Tests:* `spec/services/runners/resolve_requested_model_spec.rb`,
  `spec/temporal/activities/create_agent_run_activity_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`.
  *Code:* `Activities::RunAgentActivity`, `Runners::ResolveRequestedModel`.

- [x] **RUNNER-FALLBACK-026** — When initial managed Claude renewal fails and
  the credential remains refreshable, provisioning SHALL continue without
  writing that credential only if another admitted candidate is enabled,
  container-executable, compatible with the requested tier and eligible
  for authentication. Eligibility SHALL exclude the failed Claude
  subscription login rather than the selected runner, so a healthy non-Claude
  selection remains an eligible execution path. Paid SHALL record the missing
  login for that run and container. Dispatch SHALL skip the Claude
  subscription before CLI execution using this record, including for the
  `claude_code` alias. This skip SHALL leave other containers and distinct
  API-key runners eligible. The container SHALL request the Claude
  subscription login whenever the admitted candidate chain can attempt a
  Claude subscription runner, and a Claude API-key attempt SHALL keep its own
  credential isolation. Selected-only runs and runs without an eligible
  fallback SHALL fail provisioning when the primary requires that login.
  A non-Claude primary SHALL proceed without renewing an unused login,
  including when fallback is disabled. A missing subscription login at
  dispatch SHALL be classified as expired authentication.
  *Tests:* `spec/services/containers/provision_claude_fallback_spec.rb`,
  `spec/services/containers/provision_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`.
  *Code:* `Containers::Provision`, `Activities::RunAgentActivity`.

- [x] **RUNNER-FALLBACK-023** — When an agent runner is attempted, the system
  SHALL preserve the original selected tier and model independently from the
  per-attempt resolved runner, connection, provider and model, and from the
  model and reasoning effort the launched attempt actually requests from
  agent-harness (captured from the runtime that builds the execution plan).
  When agent-harness reports a model or reasoning effort, the attempt SHALL
  retain that value as confirmed; otherwise it SHALL retain an explicit
  unconfirmed status without inventing a value. Run details and provenance
  exports SHALL expose ordered attempt history and the successful final
  execution identity.
  *Tests:* `spec/models/agent_run_spec.rb`,
  `spec/services/run_provenance_builder_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`.
  *Code:* `AgentRun#record_runner_attempt`,
  `Activities::RunAgentActivity`, `RunProvenanceBuilder`.

- [x] **RUNNER-FALLBACK-003** — When a container abort originates from a CLI
  streaming `error`/`turn.failed` JSONL event (e.g. a Codex
  `{"type":"error",...}`), the system SHALL inspect the event's payload and:
  (a) classify it as a rate limit when the payload carries a rate-limit/quota
  signal (a real upstream 429/quota can arrive via the JSONL error transport),
  so backoff still applies; otherwise (b) classify it as a generic execution
  error — surfacing the real payload in the message so deterministic config
  faults (model-not-found, outdated CLI) can skip the circuit breaker — and
  SHALL NOT mark the runner rate-limited. The system SHALL use the executing
  runner's abort patterns and require quota or rate-limit evidence even for a
  pattern abort. OpenCode tool and text events SHALL NOT supply that evidence
  on completion or timeout, including events split across stdout log entries.
  Filtering SHALL preserve the output count used for retry decisions.
  *Code:* `Containers::Provision::OutputAbortError#source`/`#detail`,
  `StreamingEventProcessor#last_error_message`,
  `Activities::RunAgentActivity#output_abort_rate_limit_error?`.
  *Tests:* `spec/temporal/activities/run_agent_activity_spec.rb`,
  `spec/temporal/activities/run_agent_activity_no_db_spec.rb`.

- [x] **RUNNER-FALLBACK-004** — When an OpenCode-engine runner's (OpenCode or
  Kilocode) smoke preflight exits non-zero with a local storage failure
  signature (`Failed query: PRAGMA wal_checkpoint` — the state tmpfs was
  filled by a prior long attempt sharing the container), the system SHALL
  wipe and re-seed that CLI's state directory from its image seed
  (`/opt/opencode-seed` / `/opt/kilo-seed`) and retry the smoke once before
  failing the runner, so a poisoned container does not cascade into
  exhausting every sibling runner on the same engine (e.g. run 3537:
  Minimax filled the tmpfs, GLM's preflight then failed in 2.8s).
  *Code:* `Activities::RunAgentActivity#execute_smoke_with_state_repair`,
  `#runner_storage_failure?`, `#repair_runner_state_dir!`.
  *Test:* `spec/temporal/activities/run_agent_activity_spec.rb`.

- [x] **RUNNER-FALLBACK-005** — When a subscription runner has an explicitly
  configured mid-tier model, its Test action SHALL pass that resolved model to
  the harness smoke test with subscription credential isolation. If the model
  is rejected by the provider, the test SHALL use the same explicit, verified
  recovery policy as execution and report the model actually tested.
  *Code:* `Runners::TestAgent`.
  *Test:* `spec/services/runners/test_agent_spec.rb`.

- [x] **RUNNER-FALLBACK-006** — When a runner's preflight, completed transport,
  or streaming abort reports a provider-state failure, the system SHALL classify
  the provider's structured error before diagnostics are truncated: a Claude
  authentication error SHALL retain a sanitized result message even on a
  nonzero preflight exit. An expired Claude preflight SHALL record the failed
  attempt and continue to an eligible fallback if available. Without an
  eligible fallback, or after main execution begins, the run SHALL end as
  `auth_expired`. Credit
  exhaustion SHALL use the billing backoff path regardless of exit status;
  a Claude `is_error` session-limit envelope SHALL record rate-limited state and
  its harness-parsed reset time even if `subtype` is `success`; and a Codex
  structured subscription-model rejection SHALL be recorded as a configuration
  error without opening the transient circuit breaker. Tool output, prompt
  echoes, fixtures, and ordinary agent prose SHALL not create provider state.
  *Code:* `Activities::RunAgentActivity#raise_classified_provider_state!`.
  *Test:* `spec/temporal/activities/run_agent_activity_spec.rb`,
  `spec/temporal/activities/run_agent_activity_no_db_spec.rb`.

- [x] **RUNNER-FALLBACK-021** — When OpenCode runs with a configured activity
  heartbeat, Paid SHALL use the coarse idle allowance even when the harness
  advertises per-tool hooks. A missing heartbeat SHALL NOT extend the
  wall-clock deadline.
  *Code:* `Containers::HeartbeatSetup#idle_timeout_for`.
  *Tests:* `spec/services/containers/heartbeat_setup_spec.rb`,
  `spec/services/containers/provision_spec.rb`.

- [x] **RUNNER-FALLBACK-022** — When a Claude main-agent startup deadline
  expires with zero stdout/stderr and no readable configured heartbeat, the
  system SHALL persist only bounded, secret-free timeout facts and the
  `heartbeat_setup_unreadable` diagnosis, preserve the runner circuit, and
  continue to another eligible runner. A readable heartbeat, output, or dead
  container SHALL retain its existing timeout or infrastructure classification;
  startup and fallback deadlines remain finite.
  *Code:* `Activities::RunAgentActivity#run_agent_with_runner`.
  *Test:* `spec/temporal/activities/run_agent_activity_spec.rb`.

- [x] **RUNNER-FALLBACK-007** — When a provider explicitly rejects a selected
  model for the configured authentication, Paid SHALL discover alternatives
  through agent-harness in the same execution/auth context, apply explicit
  project and operator restrictions, prefer same-tier candidates, permit
  cross-tier recovery, and verify a replacement by successful preflight before
  retrying the current run. Recovery SHALL attempt at most three replacements
  per runner per run within the execution budget before normal runner fallback.

- [x] **RUNNER-FALLBACK-008** — When replacement preflight succeeds, Paid SHALL
  persist that model for the runner/auth/configuration and requested tier, reuse
  it across future runs and catalog refreshes without time-based expiry, and
  repeat recovery on a later model rejection. Reuse SHALL respect current project
  restrictions and explicit configuration changes. Concurrent recovery SHALL
  not overwrite a newer configuration or recovery decision.

- [x] **RUNNER-FALLBACK-009** — When compatibility validation skips a runner or
  runtime model recovery occurs, Paid SHALL record the rejected model, recovery
  outcome, verified replacement and tier change in visible run diagnostics.
  Failed preflights SHALL NOT become durable selections. Expired credentials,
  rate limits, transport errors, and agent prose SHALL NOT trigger model/auth
  recovery or change the configured auth/payment mode.

- [x] **RUNNER-FALLBACK-010** — When an agent run is created or resumed and its
  model selection pins a tier, the system SHALL resolve tier feasibility at
  enqueue time through the shared `Runners::TierCapability` query (the same
  contract dispatch uses) and SHALL fail the run fast with a non-retryable
  `NoTierCapableRunner` configuration error before any container branch,
  workspace, or dispatch cycle is burned, except that paused runs,
  `analyze_issue` runs (which never dispatch through the tier filter), and
  runs whose dispatch candidate order cannot be resolved are left to the
  existing dispatch-time handling (#4093).
  *Code:* `Activities::CreateAgentRunActivity#validate_tier_capability!`,
  `Runners::TierCapability`.
  *Tests:* `spec/temporal/activities/create_agent_run_activity_spec.rb`,
  `spec/services/runners/tier_capability_spec.rb`.

- [x] **RUNNER-FALLBACK-011** — When the dispatch-time tier filter removes
  every candidate from a run's runner order, the system SHALL raise a
  distinct `TierCapabilityDrifted` error whose message states that tier
  capability changed after the run was queued, so operators can distinguish
  "was feasible, drifted" from "never feasible"; an order that was already
  empty before the tier filter keeps the plain `NoTierCapableRunner` error,
  and an order emptied by the per-issue retry cap keeps the
  `IssueRunnerRetryCapExhausted` type. The dispatch-time filter remains the
  final gate regardless of the enqueue-time check (#4093).
  *Code:* `Activities::RunAgentActivity#execute`, `#build_runner_order`,
  `Runners::TierCapability`.
  *Tests:* `spec/temporal/activities/run_agent_activity_spec.rb`.

- [x] **RUNNER-FALLBACK-012** — When an automatically picked, issue-scoped
  `create_pr` or `analyze_issue` run has no runner capable of its requested
  tier, the system SHALL retain the non-retryable `NoTierCapableRunner` failure
  and count it in a separate, goal-scoped consecutive dispatch-failure history.
  After the effective per-issue runner-failure limit is reached, it SHALL park
  the issue in the existing retry-limited lane with a reason naming the tier
  and directing the operator to repair runner tier configuration or project
  model preferences. A later run that records a runner attempt SHALL reset the
  dispatch-failure streak; dispatch failures SHALL NOT be included in
  per-provider execution failure counts (#4101).
  *Code:* `Activities::RunAgentActivity`,
  `AgentRuns::IssueDispatchFailureHistory`, `Issue`.
  *Test:* `spec/temporal/activities/run_agent_activity_spec.rb`,
  `spec/services/agent_runs/issue_dispatch_failure_history_spec.rb`.

- [x] **RUNNER-FALLBACK-013** — When `agent-harness` reports a structured
  provider subscription usage limit for a runner attempt, through either the
  legacy rate-limit category or a normalized rate-limit code with subscription
  evidence, the system SHALL
  record that public attempt as `rate_limited`, mark the corresponding
  `RunnerState` unavailable until the provider-supplied reset time or a bounded
  subscription-limit retry window, and continue to eligible fallback runners.
  When every eligible runner is limited, the system SHALL park the run for
  recovery rather than report a generic execution or preflight failure.
  Diagnostics and notifications SHALL distinguish subscription usage limits
  from metered credit exhaustion, SHALL NOT tell subscription users to top up a
  metered balance, and SHALL NOT retain credentials or raw provider response
  bodies. Paid SHALL consume the public `agent-harness` result and SHALL NOT
  add provider-specific CLI parsing or direct provider calls.
  *Dependency:* `viamin/agent-harness#517`.
  *Target code:* `Activities::RunAgentActivity`, `RunnerState`.
  *Target test:* `spec/temporal/activities/run_agent_activity_spec.rb`.

- [x] **RUNNER-FALLBACK-014** — When a runner smoke preflight times out, the
  system SHALL retry that smoke only after confirming that the run's persisted
  reference still identifies its execution environment and it remains
  available without watchdog stop intent. Watchdog timeouts SHALL publish stop
  intent in their diagnostics after watchdog teardown and before escaping,
  including post-exec deadline and Docker API reclassification paths, and a pending stop SHALL reject
  reuse even while Docker reports the container running. If preparation cleanup
  invalidated or replaced the environment,
  the system SHALL retain the original timeout and diagnostics as
  the failed attempt's `preflight_timeout` outcome, SHALL NOT replace it with
  `ContainerNotProvisioned`, and MAY reprovision only through the existing
  fallback recovery policy before a later eligible runner executes. A pending
  watchdog stop SHALL require fresh infrastructure for that eligible fallback. Eligibility
  SHALL include the attempt-time tier-model resolution gate, except that
  direct-outbound runners remain eligible when their tier resolution fails.
  An explicit new provisioning cycle SHALL replace a still-running recorded
  container or runner handle and record its prior lifetime before provisioning.
  The replacement SHALL proceed only after cleanup confirms the prior environment
  is gone; an unconfirmed cleanup SHALL retain its persisted recovery reference.
  ordinary provisioning retries SHALL retain healthy-environment reuse.
  *Code:* `Activities::RunAgentActivity#run_runner_preflight!`,
  `#eligible_fallback_candidates`, `AgentRun#reuse_or_reconcile_container`,
  `AgentRun#reuse_or_reconcile_via_runner`.
  *Test:* `spec/temporal/activities/run_agent_activity_spec.rb`, `spec/models/agent_run_spec.rb`.

- [x] **RUNNER-FALLBACK-015** — When a Codex execution transcript contains
  MCP arguments, results, content, or structured content that mention a
  provider auth, rate, quota, or model-error pattern, the system SHALL treat
  that tool-authored data as untrusted task data and SHALL NOT change runner
  state or a successful execution outcome. The system SHALL use the public
  `agent-harness` Codex output-classification contract for explicit provider
  JSONL error envelopes and stderr diagnostics, preserving genuine provider
  failures even when tool data is mixed into the transcript. A classified
  authentication failure SHALL retain bounded, secret-free provenance naming
  the stream, category, event path, and terminal diagnostic instead of a
  startup transcript prefix, including when the final provider envelope has
  no trailing newline.
  *Code:* `Activities::RunAgentActivity`.
  *Test:* `spec/temporal/activities/run_agent_activity_spec.rb`.

- [x] **RUNNER-FALLBACK-018** — Failed harness and smoke preflights SHALL retain
  bounded structured diagnostics in run logs and runner attempts. Paid SHALL
  allowlist categories, normalized codes, numeric status/retry facts, and known
  stages, including public MiniMax provider-request and request-validation
  evidence; raw responses, arbitrary messages, headers, endpoints and credentials
  SHALL NOT enter those diagnostics. Smoke timeout evidence SHALL identify the
  container, attempts, and whether harness preflight passed. Unknown inspection
  or provider facts SHALL remain explicitly unavailable. Existing retry and
  rate-limit decisions SHALL remain unchanged.
  *Code:* `Activities::RunAgentActivity`.
  *Test:* `spec/temporal/activities/run_agent_activity_spec.rb`.

- [x] **RUNNER-FALLBACK-019** — While a runner's harness preflight, smoke
  retries or state repair is executing, Paid SHALL emit periodic Temporal
  heartbeats through the existing activity-thread boundary and preserve tenant
  context in the worker thread. Cancellation and preflight errors SHALL
  propagate without executing the main agent after cancellation. Preflight
  SHALL NOT invoke main-output loop detection or change smoke deadlines,
  retry counts, activity timeouts or concurrency.
  *Code:* `Activities::RunAgentActivity#run_agent_with_runner`.
  *Test:* `spec/temporal/activities/run_agent_activity_spec.rb`.

- [ ] **RUNNER-FALLBACK-020** — A container CLI smoke preflight SHALL allow a
  finite sixty-second default that includes cold startup for proxy-backed and
  direct-outbound runners. Explicit runner overrides SHALL remain authoritative,
  including shorter deadlines. Cheap harness preflight checks SHALL retain their
  ten-second deadline. Genuine timeouts/errors, stop-intent cleanup, selected-only
  restrictions, retries, cancellation and overall execution guardrails SHALL
  remain enforced.
  *Tests:* `spec/temporal/activities/run_agent_activity_spec.rb`.
  *Code:* `Activities::RunAgentActivity#preflight_timeout_seconds_for`,
  `#run_runner_preflight!`.

- [x] **RUNNER-FALLBACK-025** — When a container is stopped, missing or never
  provisioned before main execution, regardless of prior attempts, the
  activity SHALL retain a sanitized `infrastructure`
  attempt with `pre_start` stage, available container evidence and an actionable
  repair/admission release condition, then fail non-retryably as
  `PreStartInfrastructureFailed` rather than provider exhaustion. A review-goal
  run SHALL retain that release condition on its run-level review-execution
  receipt beside the terminal result category (REVIEW-RESULT-001). It SHALL NOT
  send another provider into the unavailable environment, trip provider
  circuits, infer a termination cause,
  waive review, or reset history or budgets. Cancellation SHALL retain precedence;
  supported infrastructure repair and genuine provider failures SHALL retain
  ordinary admission and bounded fallback behavior.
  *Code:* `Activities::RunAgentActivity`.
  *Tests:* `spec/temporal/activities/run_agent_activity_spec.rb`.

- [ ] **RUNNER-FALLBACK-027** — New unowned queued work and fresh retries SHALL
  retain requested selection intent and privacy requirements without persisting
  automatic runner or derived host assignments. Dispatch SHALL resolve current
  eligible runner/host candidates through existing policy, credential, circuit,
  rate-limit, time-window, quota and capacity checks. Deferrals and lost claims
  SHALL leave no tentative assignment; successful admission SHALL persist the
  pair with exclusive ownership. Soft preferences SHALL permit eligible fallback;
  explicit strict constraints SHALL remain authoritative with a waiting reason.
  Attempt provenance, budgets, deadlines, idempotency and audit records SHALL remain.
  *Tests:* `spec/jobs/process_run_queue_job_spec.rb`, `spec/models/agent_run_spec.rb`,
  `spec/requests/agent_runs_spec.rb`, `spec/services/agent_runs/bind_runner_spec.rb`,
  `spec/services/containers/resolve_host_for_run_spec.rb`, `spec/temporal/activities/queue_agent_run_activity_spec.rb`.
  *Code:* `AgentRun`, `AgentRuns::BindRunner`, `AgentRuns::AdmissionInbox`,
  `ProcessRunQueueJob`, `Projects::AgentRunsController`.

- [ ] **RUNNER-FALLBACK-028** — Automatic startup and bounded resume SHALL
  preserve a recorded runner and agent type when a workflow claim, container,
  runner handle or worktree owns execution, while
  revalidating eligibility before launch. A planned host alone SHALL NOT confer
  ownership. Unclaimed automatic work and claimed
  legacy work without a recorded runner SHALL retain default resolution.
  *Tests:* `spec/temporal/activities/create_agent_run_activity_spec.rb`.
  *Code:* `Activities::CreateAgentRunActivity`.
