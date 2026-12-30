# EARS Specs: Subscription Runner Auth

> Testable claims for the implemented managed subscription-runner auth
> lifecycle. Status markers: `[x]` implemented · `[ ]` active gap · `[D]`
> deferred. Each ID is a grep target across specs, tests, and code
> (`grep -r SUBSCRIPTION-RUNNER-AUTH-001`).

- [x] **SUBSCRIPTION-RUNNER-AUTH-001** — The managed subscription-auth
  registry SHALL expose canonical provider facts for materialization mode,
  rotation risk, and remote-safety, including remote-safe managed Codex
  native-file credentials. Supported managed materializers SHALL remain eligible
  on local backends even when remote placement is unsupported. Host-forwarded
  credentials SHALL NOT authenticate new runs on any backend.
  Remote eligibility SHALL reject expired, revoked or refresh-failed credentials;
  materialization and generation-checked harvest SHALL preserve the selected
  canonical identity without copying host credential directories.
  *Tests:* `spec/services/runners/subscription_auth_providers_spec.rb`,
  `spec/services/runners/subscription_auth_materializers_spec.rb`.
  *Code:* `Runners::SubscriptionAuthProviders`,
  `Runners::SubscriptionAuthMaterializers`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-002** — When Paid provisions Codex with a
  managed credential, the system SHALL materialize native `auth.json`, SHALL
  keep the canonical credential state and selected subscription account in Paid
  through harvest/writeback, SHALL reject missing or changed account identity
  and API-key billing substitution before and after renewal, during materialization,
  and in harvested state, and
  SHALL emit managed auth telemetry for materialization, harvest, and lease
  stages.
  Codex credential leases SHALL cover only login preparation (refresh and native
  materialization), and SHALL be released before preflight or command execution.
  Coding and standalone text sessions sharing a Codex credential SHALL execute
  concurrently. Harvest SHALL be attempted after execution even when it raises.
  Standalone Codex materialization SHALL bind the selected credential and its
  captured generation in the signed identity. Materialization and harvest
  SHALL NOT reselect a newer credential for that execution.
  A separate signed receipt SHALL bind the post-refresh materialization
  generation and execution nonce. Harvest SHALL require that receipt and SHALL
  preserve a legitimate CLI rotation after the endpoint refreshes the record,
  while rejecting later canonical updates and receipts from other executions.
  A secondary harvest error SHALL NOT replace the original execution failure.
  When execution succeeds, a raised harvest error SHALL remain visible even
  when the caller is handling an unrelated exception.
  *Tests:* `spec/services/containers/provision_codex_managed_auth_2962_spec.rb`,
  `spec/services/runners/managed_credential_lifecycle_spec.rb`,
  `spec/requests/api/standalone_text_credentials_spec.rb`,
  `spec/services/containers/standalone_text_executor_spec.rb`.
  *Code:* `Runners::SubscriptionAuthProviders`, `Runners::ManagedCredentialLifecycle`,
  `Containers::Provision`, `Containers::StandaloneTextCredential`,
  `Containers::StandaloneTextExecutor`, `Api::StandaloneTextCredentialsController`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-003** — When Gemini or Copilot managed
  subscription credentials are available, the system SHALL materialize the minimal native
  config from the managed credential and record managed telemetry, regardless of the retired rollout flag. Missing credentials SHALL direct
  operators to Runner Logins without consulting host files.
  *Tests:* `spec/services/containers/provision_managed_subscription_auth_2964_spec.rb`.
  *Code:* `Runners::SubscriptionAuthProviders`, `Containers::Provision`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-004** — The Connect Codex (`/codex_login_sessions/new`)
  and Claude Browser Login (`/claude_login_sessions/new`) pages SHALL surface
  the account's active managed credential for the matching runner key — name,
  status, and expiry only, never token material — with a link to the credential
  and a note that another login creates a second concurrent credential, and
  SHALL render exactly the fresh login flow when no active credential exists.
  *Tests:* `spec/requests/codex_login_sessions_spec.rb`,
  `spec/requests/claude_login_sessions_spec.rb`,
  `spec/models/runner_credential_spec.rb`.
  *Code:* `ActiveRunnerCredentialStatus`, `CodexLoginSessionsController`,
  `ClaudeLoginSessionsController`, `RunnerCredential#expiry_label`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-005** — Paid SHALL expose a provider-neutral
  runner login-flow registry that renders only registered flows, SHALL allow
  Claude-browser login to target `omp`, SHALL allow OpenAI device-code login to
  target `opencode`, and SHALL materialize the captured managed credentials into
  each runner's native auth state with runner-key-specific telemetry. For
  OpenCode's managed `auth.json` and OMP's managed Claude subscription
  credential, Paid SHALL also run the same pre-run refresh-plus-lease lifecycle
  as Codex and SHALL harvest rotated auth state back into the canonical
  `RunnerCredential`. Standalone text execution SHALL reuse that same
  refresh/lease/harvest lifecycle (`Runners::ManagedCredentialLifecycle`) when
  it materializes a rotating managed credential into a disposable container.
  *Tests:* `spec/requests/runner_login_flows_spec.rb`,
  `spec/services/claude_login_sessions/interactive_login_spec.rb`,
  `spec/services/codex_login_sessions/device_flow_spec.rb`,
  `spec/services/containers/provision_runner_login_flows_3463_spec.rb`,
  `spec/services/runners/managed_credential_lifecycle_spec.rb`,
  `spec/requests/api/standalone_text_credentials_spec.rb`,
  `spec/services/containers/standalone_text_executor_spec.rb`.
  *Code:* `RunnerLoginFlows::Registry`, `ClaudeLoginSessionsController`,
  `CodexLoginSessionsController`, `Runners::SubscriptionAuthProviders`,
  `Runners::SubscriptionAuthMaterializers`, `Runners::ManagedCredentialLifecycle`,
  `Containers::Provision`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-006** — When a managed rotating credential's
  access token is expired but its canonical, unrevoked native auth state has
  refresh material (including Codex's selected native account identity) and the
  provider-owned exchange is supported, provisioning
  and isolated text execution SHALL keep it eligible for one serialized refresh
  attempt before rejecting it. A revoked credential, missing refresh material,
  unsupported exchange, or unsuccessful exchange SHALL not materialize the
  expired token; it SHALL report the managed source as requiring reconnection.
  A rotating runner key whose provider-owned exchange is unsupported SHALL be
  classified `:unsupported_refresh` by the pre-run refresh attempt itself, the
  same way readiness already classifies it, instead of attempting and logging
  a doomed exchange on every call.
  An active credential that cannot use the serialized refresh path SHALL remain
  eligible until it expires.
  When concurrent credentials exist, a newer expired credential that cannot
  refresh SHALL NOT shadow an older fresh credential for readiness, routing,
  materialization, or rotation harvest.
  Host-forwarded credentials remain a distinct source and SHALL NOT be imported
  into the managed record by this recovery path.
  *Tests:* `spec/services/runners/managed_credential_lifecycle_spec.rb`,
  `spec/requests/api/standalone_text_credentials_spec.rb`,
  `spec/services/llm/request_spec.rb`,
  `spec/services/knowledge/runner_selector_spec.rb`,
  `spec/services/knowledge/runner_readiness_spec.rb`.
  *Code:* `Runners::ManagedCredentialLifecycle`, `Knowledge::RunnerSelector`,
  `Knowledge::RunnerReadiness`, `Llm::Request`,
  `Api::StandaloneTextCredentialsController`, `Containers::Provision`.

- [ ] **SUBSCRIPTION-RUNNER-AUTH-007** — When recovering a selected canonical
  Codex credential, Paid SHALL pass its private mode `0600` native store, expected
  generation and account identity, and a finite 45-second deadline through the
  supported public harness contract under the existing row lease. It SHALL
  validate the returned native credentials and metadata against the resulting
  store, selected subscription identity and fresh expiry before canonical
  persistence, SHALL preserve a newer/revoked canonical record, and SHALL remove
  private native state on success, failure and cancellation. Host auth SHALL NOT
  be imported. OpenCode's refresh exchange SHALL route through this identical
  `:codex` contract unmodified, because its canonical native auth state is
  parsed and persisted in the same `CodexCredentials::Secret` `auth.json` shape
  (#5945); OMP SHALL retain its distinct existing `:claude` exchange contract.
  Implementation and operating release adoption remain tracked separately by
  #5280, #5262 and #5208.
  *Tests:* `spec/services/runners/managed_credential_lifecycle_codex_recovery_spec.rb`,
  `spec/services/runners/managed_credential_lifecycle_spec.rb`.
  *Code:* `Runners::ManagedCredentialLifecycle`, `Runners::RefreshCodexCredential`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-008** — When Test Runner completes, it SHALL
  expose the actual execution path and the observed authentication source when
  container materialization telemetry establishes one; a host health-check
  result or absent telemetry SHALL be reported as unconfirmed. For a
  subscription runner, it SHALL separately report the canonical managed
  credential's non-mutating standalone-audit readiness using the shared
  lifecycle classification. A passing host-forwarded or unconfirmed smoke test
  SHALL NOT imply that a standalone acceptance audit can use the managed
  credential. The response and UI SHALL contain only bounded source and
  readiness categories, never credential contents.
  *Tests:* `spec/services/runners/test_agent_spec.rb`,
  `spec/requests/runners_spec.rb`,
  `spec/lib/test_agent_controller_node_harness_spec.rb`.
  *Code:* `Runners::TestAgent`, `TestAgentHealthCheckFallback`,
  `Runners::ManagedCredentialLifecycle`, `RunnersController`,
  `test_agent_controller.js`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-009** — When a rotating managed credential is
  materialized, Paid SHALL persist trusted provenance binding its runner key,
  canonical credential identity and generation, agent run, and container lifecycle.
  Login preparation and writeback SHALL resolve their credential source from
  that provenance, and harvest SHALL write only to that still-current,
  unrevoked materialized record.
  Missing, host-forwarded, replacement-container, changed-selection, or stale
  provenance SHALL be explicitly skipped and SHALL NOT establish managed readiness
  or import native auth into a canonical credential.
  *Tests:* `spec/services/containers/provision_codex_managed_auth_2962_spec.rb`,
  `spec/services/containers/standalone_text_executor_spec.rb`,
  `spec/requests/api/standalone_text_credentials_spec.rb`.
  *Code:* `Containers::Provision`, `RunnerAuthMaterialization`,
  `Containers::StandaloneTextExecutor`, `Api::StandaloneTextCredentialsController`.

- [x] **RUNNER-LOGIN-NAV-001** — The application-wide Operations menu
  (desktop and mobile) SHALL expose a single provider-neutral "Runner
  Logins" entry point to the login-flow picker (`new_runner_login_flow_path`)
  in place of the Codex-only "Codex Login" item, gated on the same
  owner/admin authorization the picker itself enforces (`RunnerCredential`
  policy). The Runners page header SHALL NOT duplicate that entry point with
  its own "Connect Runner" button; discoverability SHALL instead be
  preserved via a login-flow-picker link in the Runners page empty state and
  the Add Runner form. The deep-linked Codex-specific route
  (`new_codex_login_session_path`) SHALL remain routed and functional
  without a dedicated nav entry.
  *Tests:* `spec/requests/dashboard_spec.rb`, `spec/requests/runners_spec.rb`,
  `spec/requests/codex_login_sessions_spec.rb`.
  *Code:* `app/views/layouts/application.html.erb`,
  `app/views/runners/index.html.erb`, `app/views/runners/_form.html.erb`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-010** — Claude credential expiry SHALL interpret
  native Unix milliseconds, Unix seconds, and ISO 8601 dates consistently across
  managed credential classification, refresh scheduling, and auth health.
  Expired native credentials SHALL NOT appear fresh because their expiry unit
  was ignored or misread. Unknown or malformed expiry SHALL remain unknown.
  *Tests:* `spec/services/claude_credentials/secret_spec.rb`,
  `spec/services/runners/auth_health_spec.rb`,
  `spec/services/containers/provision_spec.rb`.
  *Code:* `ClaudeCredentials::Secret`, `Runners::AuthHealth`, `Containers::Provision`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-011** — Claude browser login SHALL use a
  bidirectional upgraded Docker exec stream with a pseudo-terminal, deliver the
  submitted code to the same live process, and wait for its final exit status
  before capturing credentials. The stream SHALL have a finite session deadline
  and release its input-copy thread when the remote process exits, even while
  the caller's input pipe remains open. No host login SHALL be required.
  *Tests:* `spec/services/claude_login_sessions/interactive_login_spec.rb`,
  `spec/services/containers/docker_exec_with_stdin_spec.rb`.
  *Code:* `ClaudeLoginSessions::InteractiveLogin`, `Containers::DockerExecWithStdin`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-012** — Claude browser login SHALL capture only
  a complete HTTPS OAuth URL on claude.com or claude.ai, preserving query values
  across output chunks and excluding terminal control sequences. The login page
  SHALL offer an external sign-in link without opener/referrer access and a copy
  control with accessible success/failure feedback. Starting login SHALL immediately
  show a busy submit label and visible status, prevent repeat submission while
  pending, and restore the form controls when the request ends.
  *Tests:* `spec/services/claude_login_sessions/interactive_login_spec.rb`,
  `spec/requests/claude_login_sessions_spec.rb`.
  *Code:* `ClaudeLoginSessions::InteractiveLogin`, `claude_login_sessions/show`,
  `clipboard_controller.js`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-013** — Browser-login network waits, code-queue
  waits, and periodic sleeps SHALL NOT hold Rails execution/reload protection or
  database connections. Application callbacks SHALL enter short executor and
  tenant contexts using current records. Blocking code reads SHALL use a separate
  Redis connection from heartbeat and submission commands. A worker failure SHALL
  fail the session visibly and clean up the native process and coordination state,
  including credential-validation failures raised after finalization cleanup.
  *Tests:* `spec/services/claude_login_sessions/interactive_login_spec.rb`,
  `spec/services/claude_login_sessions/coordination_spec.rb`.
  *Code:* `ClaudeLoginSessions::InteractiveLogin`, `ClaudeLoginSessions::Coordination`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-014** — Successful browser-code submission
  SHALL lead to a confirmation-in-progress screen without another code form.
  Starting and authorizing states SHALL refresh automatically; awaiting-code and
  terminal states SHALL NOT poll. After credential capture, the session route
  SHALL redirect to its safe return path or provider credential management with
  a success message. Failed authorization SHALL show its failure without a
  success redirect. Expired sessions SHALL show expiration and a restart action
  without continuing to poll.
  *Tests:* `spec/requests/claude_login_sessions_spec.rb`.
  *Code:* `ClaudeLoginSessionsController`, `claude_login_sessions/show`,
  `login_status_controller.js`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-015** — Native browser capture SHALL reject a
  missing/non-string access token, unknown expiry, or expired credential without
  replacing the canonical credential. Credential persistence and session completion
  SHALL be atomic. Finalization SHALL recheck terminal state and the session
  deadline under its row lock before capturing credentials.
  *Tests:* `spec/services/claude_login_sessions/interactive_login_spec.rb`.
  *Code:* `ClaudeLoginSessions::InteractiveLogin`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-016** — When provisioning Claude native
  credentials, Paid SHALL make the private config tmpfs writable by the non-root
  agent, create credential files with private permissions, and reject failed or
  indeterminate writes before recording materialization success. Error messages
  SHALL NOT include credential contents or raw command output.
  *Tests:* `spec/services/containers/provision_spec.rb`.
  *Code:* `Containers::Provision`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-017** — Provider credential-management views
  SHALL separately list policy-scoped canonical runner OAuth connections for
  the selected runner or LLM-provider category. Each connection SHALL identify
  its runner/provider, secret-free state, and expiry, and offer reconnect plus
  available management navigation. The integration/API-key empty state SHALL
  explain that it does not mean a runner OAuth connection is absent. Revoked,
  expired, and another account's credentials SHALL remain accurately scoped;
  no token, refresh material, or native JSON SHALL be rendered or duplicated.
  An existing OAuth credential linked to a completed login session in the same
  account SHALL retain Runner Login classification after legacy refresh or
  rotation, even when its metadata predates the stable origin field. Later
  credential writes SHALL retain that origin independently of session retention.
  Failed or unfinished sessions and non-OAuth keys SHALL NOT supply that origin.
  A completed runner login SHALL redirect to this truthful default,
  while a validated return path remains unchanged. Runner Settings SHALL also
  use the shared runtime credential selector, including fresh-before-refreshable
  precedence. They SHALL show the selected Runner Login connection when present,
  otherwise the most recent managed OAuth connection and its state, and identify
  whether that connection or a setup token is selected for runs. A selected
  expired but recoverable connection SHALL explain that refresh is required
  before use; rendering SHALL NOT perform a provider refresh. They SHALL direct
  expired or revoked connections to Runner Logins, and explain that
  subscription runs require managed credentials from Runner Logins.
  *Tests:* `spec/requests/claude_login_sessions_spec.rb`,
  `spec/requests/codex_login_sessions_spec.rb`,
  `spec/requests/integration_credentials_spec.rb`,
  `spec/requests/runners_spec.rb`, `spec/system/runner_oauth_connections_spec.rb`.
  *Code:* `ClaudeLoginSessionsController`, `CodexLoginSessionsController`,
  `IntegrationCredentialsController`, `RunnersController`, `RunnerCredential`,
  `integration_credentials/index`, `runners/edit`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-018** — The pinned `agent-harness` release's
  `AgentHarness::Authentication.exchange_refresh_token_supported?` SHALL be the
  single source of truth for whether a rotating runner key can reach
  `:refreshable` readiness; Paid's own `ManagedCredentialLifecycle::ROTATING_RUNNER_KEYS`
  listing a runner key SHALL NOT by itself imply the harness can exchange its
  refresh token. The cross-flow renewal-coverage matrix (every OAuth entry
  point, subscription or integration, and its verified renewal mechanism)
  SHALL be kept current in `oauth-renewal-coverage-audit-2026-12-01.md` and
  revised whenever a provider's verified harness capability changes.
  *Tests:* `spec/services/runners/managed_credential_lifecycle_spec.rb`.
  *Code:* `Runners::ManagedCredentialLifecycle`, `AgentHarness::Authentication`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-019** — Managed Claude native credentials
  SHALL refresh before execution, retain their shared execution lease through
  generation-checked harvest, and bind provenance to the selected credential
  and container. An unselected Claude fallback SHALL NOT renew or wait on a
  busy lease during another runner's provisioning; renewal occurs when that
  fallback executes. Successful deferred materialization SHALL enable the
  per-execution subscription auth marker. Refresh persistence SHALL compare the
  pre-exchange generation under a row lock and discard output when a reconnect
  or revocation changed the canonical record during exchange. Warm containers
  SHALL defer native credential seeding until claim. Scheduled maintenance SHALL refresh only account-scoped managed
  credentials under their existing leases. Provider exception contents SHALL NOT
  appear in refresh failure logs.
  *Tests:* `spec/jobs/claude_credential_keep_warm_job_spec.rb`,
  `spec/services/containers/provision_spec.rb`.
  *Code:* `ClaudeCredentialKeepWarmJob`, `Containers::Provision`,
  `Runners::ManagedCredentialLifecycle`.

- [ ] **SUBSCRIPTION-RUNNER-AUTH-020** — When a Gemini managed credential's
  access token is expired, Paid SHALL renew it through the provider-owned
  exchange and SHALL report the credential as refreshable. That capability is
  blocked on the `agent-harness` release that adds the Google OAuth2
  refresh-token exchange for the `gemini` provider
  ([viamin/agent-harness#636](https://github.com/viamin/agent-harness/issues/636));
  the pinned release advertises
  `exchange_refresh_token_supported?(:gemini) == false`, and Paid SHALL NOT
  implement a Google OAuth2 token exchange itself. Until that release ships,
  the Gemini adapter SHALL report refresh and harvest as unsupported, an expired
  Gemini managed credential SHALL require reconnection rather than an exchange
  attempt, and managed Gemini materialization SHALL stay remote-safe and
  unchanged.
  *Tests:* `spec/services/runners/subscription_auth_providers_spec.rb`,
  `spec/services/runners/managed_credential_lifecycle_spec.rb`.
  *Code:* `Runners::SubscriptionAuthProviders`, `Runners::ManagedCredentialLifecycle`.

- [ ] **SUBSCRIPTION-RUNNER-AUTH-021** — Before Paid scopes a Copilot managed
  credential renewal flow, the system SHALL retain inspectable external
  evidence from an authorized Copilot CLI session that identifies whether the
  actual captured credential is a long-lived token or an expiring,
  refreshable token under its owning organization's GitHub token-expiration
  setting. Until that evidence and an agent-harness exchange capability are
  available, Copilot refresh and harvest SHALL remain unsupported; parser
  compatibility with previously stored JSON shapes SHALL NOT be treated as
  evidence of a provider refresh-token contract.
  *Evidence:* authorized Copilot CLI capture and GitHub provider documentation
  (#5947).
  *Tests:* `spec/services/copilot_credentials/secret_spec.rb`,
  `spec/services/runners/subscription_auth_providers_spec.rb`.
  *Code:* `CopilotCredentials::Secret`,
  `Runners::SubscriptionAuthProviders`.

- [ ] **SUBSCRIPTION-RUNNER-AUTH-022** — When a managed native Claude access
  token approaches or passes expiry and has a supported refresh grant, Paid
  SHALL attempt bounded renewal through agent-harness, without provider I/O
  under a database lock or changes to the parent process environment. Failed,
  malformed, revoked or superseded exchanges SHALL NOT overwrite canonical
  credentials.
  Successful renewal SHALL preserve Runner Login origin when recording the
  server-refresh source, including credentials without an explicit origin field.
  Provider-owned typed failure metadata SHALL survive the private
  child boundary without exposing raw messages; unknown or legacy untyped
  metadata SHALL NOT establish an invalid grant or require browser login.
  Non-retryable, allowlisted invalid-grant authentication failures SHALL require
  reconnection and suppress maintenance exchanges for that canonical generation,
  without changing its token, expiry or revocation state. A superseding
  canonical write SHALL NOT inherit an older generation's rejection.
  A validated native commit observed after the exchange deadline
  SHALL be persisted without another provider call; caller cancellation,
  including the operating drain's `Interrupt`, SHALL propagate only after the
  bounded canonical write. Warm containers SHALL defer native credential seeding until run
  claim. Maintenance and execution SHALL serialize refresh and harvest
  for the selected credential; lease contention SHALL fail closed. Native
  runtime rotations SHALL persist only to their original record and generation.
  An unreadable stored record SHALL NOT prevent maintenance of healthy records;
  its contents and failure message SHALL NOT be logged or overwritten.
  A run selecting another runner SHALL NOT block on renewal or lease contention
  for optional Claude material. A later explicit Claude execution SHALL obtain
  its own managed lease; existing host and environment-token bindings SHALL NOT
  switch to another managed identity. Long-lived tokens SHALL remain unchanged. Reconnect and provider usage limits
  SHALL remain distinct from successful renewal.
  *Tests:* `spec/services/runners/refresh_claude_credential_spec.rb`,
  `spec/services/runners/managed_credential_lifecycle_spec.rb`,
  `spec/services/containers/resolve_host_for_run_spec.rb`,
  `spec/services/containers/provision_spec.rb`,
  `spec/services/containers/standalone_text_executor_spec.rb`,
  `spec/requests/api/standalone_text_credentials_spec.rb`,
  `spec/jobs/claude_credential_keep_warm_job_spec.rb`,
  `spec/services/containers/provision_runner_auth_attempt_telemetry_2960_spec.rb`,
  `spec/integration/runners/managed_credential_lifecycle_redis_spec.rb`,
  `spec/config/claude_lease_workflow_file_spec.rb`.
  *Code:* `Runners::RefreshClaudeCredential`, `Runners::ManagedCredentialLifecycle`,
  `Containers::Provision`, `Containers::ResolveHostForRun`,
  `Containers::StandaloneTextExecutor`, `Api::StandaloneTextCredentialsController`,
  `ClaudeCredentialKeepWarmJob`.

- [x] **SUBSCRIPTION-RUNNER-AUTH-023** — New subscription runs using the managed
  provider registry SHALL use only account-scoped managed credentials. Runners
  outside that registry SHALL retain their separate supported auth contracts;
  they SHALL NOT gain host credential forwarding. Host files, environment tokens, host CLI
  sessions, and mounted credential directories SHALL NOT supply or receive
  subscription credentials. Missing or unusable credentials SHALL require Runner
  Logins without silently substituting API billing. Historical auth telemetry
  SHALL remain readable. Managed refresh, leases, generation checks, harvest,
  tenant isolation, and explicitly configured API-key runners SHALL retain their
  contracts. Host selection and provisioning SHALL use the same fresh-before-
  refreshable credential selection and reject malformed managed payloads.
  A changed Claude materialization generation SHALL require reprovisioning
  before refresh or execution. Secondary shared-lease or logging failures SHALL
  NOT replace the execution failure. Auth notifications SHALL select the usable
  connection and ignore refresh attempts from earlier credential generations.
  Explicit API-key runners SHALL NOT inherit managed subscription credentials
  for the same CLI. Provisioning SHALL limit managed credentials to the selected
  runner and its authorized fallback chain; unused connections SHALL NOT delay
  provisioning or expose their secrets in another runner's environment. A missing primary login SHALL NOT block backend admission when
  an explicitly configured usable fallback exists; selected-only runs SHALL NOT
  use that exception. Unusable Claude credentials SHALL NOT be injected into the
  execution environment. Unregistered provider login flows SHALL NOT be advertised.
  *Tests:* `spec/services/runners/subscription_auth_eligibility_managed_only_spec.rb`,
  `spec/services/containers/provision_managed_subscription_auth_2964_spec.rb`,
  `spec/services/containers/provision_managed_auth_review_spec.rb`,
  `spec/services/containers/resolve_host_for_run_spec.rb`,
  `spec/services/notifications/rules/runner_subscription_auth_ineligible_spec.rb`.
  *Code:* `Containers::Provision`, `Containers::ResolveHostForRun`,
  `Runners::SubscriptionAuthEligibility`, `Runners::AuthHealth`,
  `Activities::RunAgentActivity`, `Runners::TestAgent`.
