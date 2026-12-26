# EARS Specs: Live Web App Preview

> Testable claims for live preview and interactive verification. Status
> markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code
> (`grep -r LIVE-PREVIEW-001`).

- [x] **LIVE-PREVIEW-001** — When preview provisioning is invoked for an agent
  run, the system SHALL boot the app container, provision service dependencies,
  manage preview tunnel state, and restore baseline service state during
  cleanup. The environment passed to repository-controlled setup and app
  startup commands SHALL be built from a non-secret allowlist so host
  credentials (`RAILS_MASTER_KEY`, `SECRET_KEY_BASE`, `RAILS_TEST_KEY`, and
  similar) are not exposed to repo-controlled code.
  *Code:* `app/services/previews/provision.rb`.
  *Test:* `spec/services/previews/provision_spec.rb`.

- [x] **LIVE-PREVIEW-002** — When project verification is enabled for an agent
  run, the system SHALL provision a browser sidecar, attach the playwright-mcp
  MCP definition, and publish the resulting browser connection into the run's
  MCP state.
  *Code:* `app/services/agent_runs/verification.rb`,
  `app/temporal/activities/provision_browser_container_activity.rb`.
  *Test:* `spec/services/agent_runs/verification_spec.rb`,
  `spec/temporal/activities/provision_browser_container_activity_spec.rb`.

- [x] **LIVE-PREVIEW-003** — When a user starts or restarts a project preview,
  the system SHALL invoke real preview provisioning rather than marking a new
  `PreviewSession` ready without a live app, tunnel, or container.
  *Code:* `app/controllers/projects_controller.rb`,
  `app/jobs/preview_sessions/provision_job.rb`.
  *Test:* `spec/services/previews/lifecycle_spec.rb`,
  `spec/requests/projects_spec.rb`,
  `spec/jobs/preview_sessions/expire_job_spec.rb`.

- [x] **LIVE-PREVIEW-004** — When a preview is served at `/previews/:token`,
  the system SHALL route the root-path experience through the tunnel-backed
  proxy path instead of mixing real proxying with controller-side simulated
  preview fallback. The middleware SHALL resolve the existing Warden session
  user and preload its account inside the narrow system-read bootstrap before
  tenant-scoped policy evaluation; it SHALL restore the caller's RLS context
  on success and error and SHALL retain cross-account and project-role denials.
  *Code:* `app/middleware/previews_proxy.rb`, `app/controllers/previews_controller.rb`.
  *Test:* `spec/middleware/previews_proxy_spec.rb`, `spec/requests/previews_spec.rb`,
  `spec/requests/projects_spec.rb`.
  *Issue:* #5078 (acceptance-discovered preview-session bootstrap regression).

- [x] **LIVE-PREVIEW-005** — When an agent performs interactive verification,
  the system SHALL persist a verification outcome and related artifacts beyond
  browser-sidecar provisioning so review flows can see what the agent actually
  verified.
  *Code:* `app/services/agent_runs/verification_result_recorder.rb`,
  `app/services/agent_runs/verification_prompt.rb`.
  *Test:* `spec/services/agent_runs/verification_result_recorder_spec.rb`,
  `spec/services/agent_runs/verification_prompt_spec.rb`.

- [x] **LIVE-PREVIEW-010** — When interactive verification records an outcome,
  the system SHALL retain agent-reported status and browser claims separately
  from recorder-owned commit, runtime, artifact, and freshness observations.
  It SHALL represent passed, failed, skipped, and not-run criterion coverage
  without treating an unobserved report, screenshot, or app log as proof of an
  arbitrary acceptance criterion; it SHALL expose missing, inaccessible,
  oversized, forged, and stale evidence explicitly. Recorder-retained artifacts
  SHALL use the existing project storage namespace and run-owned provenance;
  this evidence SHALL not grant merge authority.
  Container-backed recording SHALL observe the run-owned execution environment
  before cleanup, including commit identity, repository inputs and log files,
  without reading a same-named worker directory. Receipt reads SHALL be
  byte-bounded; unsafe, changing or unavailable files SHALL NOT become passed
  evidence. Local-worktree callers SHALL retain safe local reads.
  An explicit receipt run identity SHALL match the current run. Legacy receipts
  without that identity SHALL remain reported evidence with an explicit
  limitation; unobserved container revisions SHALL NOT imply current freshness.
  Post-push fallback SHALL preserve an observed run identity without binding a
  new legacy receipt. Git observations SHALL stop within their own deadline
  and SHALL NOT initiate network fetches. Verification transient paths SHALL
  remain excluded from agent commits even when evidence cleanup is unavailable.
  A recording that persists nothing SHALL still remove transient files; only a
  persistence failure that observed a receipt SHALL preserve it for retry. An
  absent path at an observed repository revision SHALL be contradicted, while a
  failed repository observation SHALL remain unavailable.
  *Code:* `app/services/agent_runs/verification_result_recorder.rb`,
  `app/services/agent_runs/verification_workspace.rb`,
  `app/services/containers/git_operations.rb`.
  *Test:* `spec/services/agent_runs/verification_result_recorder_spec.rb`,
  `spec/services/agent_runs/verification_workspace_spec.rb`,
  `spec/services/containers/git_operations_spec.rb`.

- [x] **LIVE-PREVIEW-011** — For every issue implementation run, regardless of
  whether interactive verification is enabled, the agent SHALL be instructed
  to provide each
  criterion's selected verification kind and concrete test-result or other
  inspectable-evidence references. The recorder SHALL preserve those
  references as reported data and SHALL expose failed, skipped, and not-run
  criteria without deriving passed coverage from a test name, agent prose,
  browser steps, or a skipped ephemeral job. Runtime configuration, browser
  claims, and app-log evidence SHALL remain gated by interactive verification.
  *Code:* `app/services/agent_runs/verification_prompt.rb`,
  `app/services/agent_runs/verification_result_recorder.rb`.
  *Test:* `spec/services/agent_runs/verification_prompt_spec.rb`,
  `spec/services/agent_runs/verification_result_recorder_spec.rb`.

- [x] **LIVE-PREVIEW-013** — When an issue implementation run supplies a
  criterion rationale and bounded inspected inputs, the recorder SHALL retain
  the rationale and limitations separately from the semantic criterion result
  and SHALL mechanically label each input `verified`, `contradicted`, `stale`,
  or `unavailable`. Repository inputs SHALL require a contained path, the
  reviewed revision, and a matching digest; artifact inputs SHALL be matched
  against the artifacts the recorder retained for the run; test-execution,
  external, and human claims SHALL remain `unavailable` because Paid does not
  attest to them. A missing path, changed digest, wrong revision, or
  unretrieved artifact SHALL NOT produce a verified receipt. Agent-supplied
  criterion text SHALL be bounded and redacted before persistence. Input
  validation SHALL NOT promote the criterion's semantic coverage or grant
  merge authority, and legacy reports without inputs SHALL remain
  reported-only.
  *Code:* `app/services/agent_runs/verification_result_recorder.rb`,
  `app/services/agent_runs/verification_prompt.rb`.
  *Test:* `spec/services/agent_runs/verification_result_recorder_spec.rb`,
  `spec/services/agent_runs/verification_prompt_spec.rb`,
  `spec/views/agent_runs/criterion_evidence_partial_spec.rb`.

- [x] **LIVE-PREVIEW-012** — When an interactive create-PR run's checkout
  contains the conventional `.paid/journeys.md` guide, the verification prompt
  SHALL direct the agent to read it and select the journey covering the changed
  surface. The guide SHALL reuse screenshot configuration for routes,
  authentication, and seed data; the journey seed SHALL persist an explicit
  ownership marker on the account it creates and SHALL reuse or remove only
  accounts carrying that marker, so an unmarked account colliding on the
  journey slug or email SHALL be refused; agent-reported steps or screenshots
  alone SHALL remain unverified evidence under the existing result contract.
  The guide's documented application-launch command SHALL remain aligned with
  `Screenshots::RuntimePlan` and one the agent's own execution container can
  run directly. The agent-image workflow SHALL resolve the documented command
  against that image and SHALL fail when the container cannot run it.
  *Code:* `app/services/agent_runs/verification_prompt.rb`,
  `.paid/journeys.md`, `bin/paid-journey`,
  `app/services/screenshots/seed_data/paid_journey.rb`,
  `db/migrate/20261111051641_add_seed_owner_to_accounts.rb`.
  *Test:* `spec/services/agent_runs/verification_prompt_spec.rb`,
  `spec/services/screenshots/seed_data/paid_journey_spec.rb`,
  `spec/system/paid_project_journey_spec.rb`,
  `spec/config/agent_image_build_script_spec.rb`,
  `scripts/test-paid-journey-launch-contract.sh`,
  `scripts/test-paid-journey-launch-contract-inner.sh`.

- [x] **LIVE-PREVIEW-006** — When a Playwright trace is recorded for a real
  agent run, the system SHALL publish it through the same durable key contract
  that the trace viewer UI expects.
  *Code:* `app/services/screenshots/storage.rb`,
  `app/services/previews/trace_viewer.rb`, `app/helpers/application_helper.rb`.
  *Test:* `spec/services/screenshots/storage_spec.rb`,
  `spec/services/previews/trace_viewer_spec.rb`,
  `spec/helpers/application_helper_trace_viewer_spec.rb`,
  `spec/views/projects/trace_viewer_partial_spec.rb`.

- [D] **LIVE-PREVIEW-007** — When future live-preview sessions record their own
  human-driven traces, the system SHALL expose those session-specific viewer
  links as a separate contract from screenshot-comment / agent-run trace
  artifacts.

- [x] **LIVE-PREVIEW-008** — When the tunnel server generates its live
  `server.toml`, the system SHALL derive service bindings from the backend
  abstraction (`list_preview_containers`) rather than Docker-specific container
  filters, so a remote or non-Docker backend can supply preview containers
  without a local Docker socket.
  *Code:* `app/services/previews/tunnel_manager.rb`,
  `app/services/containers/backends/base.rb`,
  `app/services/containers/backends/local_docker.rb`,
  `app/services/containers/backends/remote_docker.rb`,
  `app/services/containers/backends/swarm.rb`.
  *Test:* `spec/services/previews/tunnel_manager_spec.rb`.

  Empty preview sets SHALL emit an explicit server services table accepted by
  Rathole. Server and client Noise configurations SHALL supply a stable private
  key and its matching pinned public key derived from the shared token.

- [x] **LIVE-PREVIEW-009** — When the preview proxy forwards a request to the
  tunneled container, the system SHALL apply a strict allowlist of upstream
  request headers so browser-attached credentials (Cookie, Authorization, and
  any Paid/session-specific credential header) never reach
  repository-controlled preview code. X-CSRF-Token and X-XSRF-Token SHALL be
  forwarded rather than dropped, since browsers never attach them
  automatically and dropping them breaks the preview app's own header-based
  CSRF protection. The same allowlist applies to WebSocket upgrade requests
  in addition to the Connection/Upgrade and Sec-WebSocket-* headers the
  upstream needs to complete the handshake.
  *Code:* `app/middleware/previews_proxy.rb`.
  *Test:* `spec/middleware/previews_proxy_spec.rb`.
