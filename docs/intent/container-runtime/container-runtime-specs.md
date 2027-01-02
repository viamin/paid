# EARS Specs: Container Runtime

- [x] **CONTAINER-RUNTIME-089** — When an account API-runner host preference or
  the legacy `API_RUNNER_CONTAINER_HOST` default names a configured backend,
  queued runs using an API-key-authenticated runner SHALL
  default to that backend after runner binding and before host admission.
  Subscription and unconfigured defaults SHALL remain unchanged. Explicit and
  stored preferred hosts SHALL take precedence. Invalid configuration SHALL
  fail clearly; normal compatibility, execution controls, capacity and quotas
  SHALL remain enforced, and existing running ownership SHALL NOT change.
  Unclaimed runs using the API default without an explicit runner restriction
  SHALL retain automatic runner fallback and recompute auth-dependent host
  placement for the replacement runner. Host admission deferrals SHALL NOT
  manufacture selected-only runner restrictions
  or stored API-default host preferences. Only a successful dispatch claim SHALL
  snapshot selected-runner-only execution and preserve that admitted runner
  through automatic workflow startup and resume, and disable host fallback;
  explicit or stored preferred selections SHALL retain
  their existing runner policy and preflight rerouting, and the lightweight
  goals of LLM-ROUTING-015 SHALL retain automatic runner and host fallback.
  Admission SHALL preserve the observed API placement decision when configuration
  changes after host selection. Existing container ownership SHALL remain pinned
  even when the API default is removed.
  Account owners and administrators SHALL manage the API preference through
  account Docker-host placement settings. It SHALL persist in the database,
  reference an enabled host belonging to that account, take precedence over
  the deployment default, and apply to subsequent dispatch without requiring
  an environment reload. Other runner preferences SHALL remain unchanged.
  *Code:* `TenantSetting`, `Containers::HostRegistry`,
  `Containers::ApiRunnerHost`, `Containers::BackendScheduler`,
  `ProcessRunQueueJob`, `Activities::CreateAgentRunActivity`.
  *Tests:* `spec/services/containers/host_registry_spec.rb`,
  `spec/services/containers/api_runner_host_spec.rb`,
  `spec/services/containers/backend_scheduler_spec.rb`,
  `spec/jobs/process_run_queue_job_spec.rb`,
  `spec/models/tenant_setting_spec.rb`,
  `spec/requests/account_docker_host_preferences_spec.rb`,
  `spec/requests/tenant_configurations_spec.rb`,
  `spec/temporal/activities/create_agent_run_activity_spec.rb`.

> Testable claims for the shipped container execution, routing, service, and
> capacity model.
> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.

- [x] **CONTAINER-RUNTIME-091** — Remote workspace deletion SHALL use the
  owning backend connection and SHALL NOT delete a same-name volume on the
  default daemon. Remote missing/error responses SHALL retain their existing
  idempotency/failure behavior. Workspace janitors SHALL preserve queued,
  running, paused, rate-limited and recovery-waiting owners and unexpired
  retention on their owning backend, including planned-host ownership after
  container references are cleared. Recorded host SHALL take precedence;
  unfinished work with unknown placement SHALL remain protected. Cleanup SHALL
  reread and lock an existing owner through deletion, preserve mounted-volume
  protection, and retain pool/collector behavior and tenant boundaries. Per-run
  cleanup SHALL apply the same lifecycle protection and SHALL treat the persisted
  `/workspace` mount as a named volume, preserving actual host bind mounts.
  *Tests:* `spec/services/containers/backends/remote_docker_spec.rb`,
  `spec/jobs/docker_orphan_cleanup_job_spec.rb`,
  `spec/jobs/agent_run_resource_janitor_job_spec.rb`,
  `spec/models/agent_run_spec.rb`.
  *Code:* `Containers::Backends::RemoteDocker`, `DockerOrphanCleanupJob`,
  `AgentRunResourceJanitorJob`, `AgentRun`.

- [x] **CONTAINER-RUNTIME-088** — When provisioning a new ordinary agent container,
  Paid SHALL default Bundler dependencies and Cargo registry/cache state beneath the
  configured disk-backed workspace in a Git-excluded directory, rather than the
  bounded `/tmp` tmpfs. The directory SHALL remain run-scoped and retain existing
  workspace cleanup and isolation. Prepared review images SHALL retain their
  verified Bundler path. The environment override SHALL work with existing agent
  images and custom workspace mounts without an additional Codex writable path.
  Maintenance and layered-verification audit runs SHALL default writable dependency
  state to container-temporary storage outside their sealed checkout. Execution
  in an existing ordinary container SHALL retain its configured dependency paths
  so reconnecting or claiming a warm container does not discard installed gems
  or Cargo state. Explicit command environment overrides SHALL retain precedence.
  *Tests:* `spec/services/containers/provision_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`.
  *Code:* `Containers::Provision`, `Activities::RunAgentActivity`.

- [x] **CONTAINER-RUNTIME-086** — Before an ordinary coding image is admitted
  for a repository revision whose frozen dependencies require Temporal's native
  source build, Paid SHALL provide the repository-pinned Rust, Cargo, protoc,
  libclang, and unzip inputs in that nonroot isolated image and smoke-test the
  frozen dependency installation and `require "temporalio"` against the exact
  lockfile revision. The receipt SHALL retain the image digest when available;
  a mutable tag remains unavailable provenance rather than an asserted image
  identity. A failed readiness check SHALL prevent that image from being
  represented as ready and name rebuilding/publishing a compatible image as
  the bounded recovery; it SHALL not retry coding work or reset its allowance.
  *Tests:* `spec/config/agent_image_build_script_spec.rb`,
  `scripts/test-agent-image-inner.sh`.

- [x] **CONTAINER-RUNTIME-058** — When a selected run host differs from a
  configured service's host, Paid SHALL provision a separate host-scoped runtime
  on the selected host without moving or stopping existing consumers. Runtime
  identity SHALL survive cleanup; run references, database credentials,
  metrics, and cleanup SHALL identify the actual runtime. Service declarations
  and environment keys SHALL preserve the configured name. Concurrent requests
  SHALL reuse one runtime per source and host within the same account.
  Runtime names SHALL be opaque internal identifiers so an unrelated configured
  service name does not prevent runtime creation.
  A differing runtime configuration SHALL fail explicitly until drained and
  recreated. Source deletion SHALL be rejected while runtimes reference it.
  Account teardown SHALL remove runtime children before their configured sources.
  *Tests:* `spec/services/containers/service_provisioner_spec.rb`,
  `spec/models/service_container_spec.rb`, `spec/requests/service_containers_spec.rb`.

- [x] **CONTAINER-RUNTIME-059** — Agent containers SHALL receive read-only
  rootfs, dropped capabilities except `NET_RAW`, and no-new-privileges through
  Docker's `HostConfig`. Writable workspace and tmpfs paths SHALL remain usable
  by the configured non-root agent. Claude global configuration and its atomic
  replacement files SHALL use the private writable Claude directory through
  `CLAUDE_CONFIG_DIR`. Pi home state at `/home/agent/.pi` SHALL use a 64 MiB,
  mode-0700 tmpfs for request-scoped authentication and CLI state.
  OMP home state at `/home/agent/.omp` SHALL use a 256 MiB,
  mode-0700 tmpfs with agent ownership established through both batched and
  fallback setup. Docker inspection SHALL report the effective restrictions,
  and ordinary agent execs SHALL NOT gain setup privileges.
  *Tests:* `spec/services/containers/provision_spec.rb`,
  `spec/services/containers/provision_for_chat_spec.rb`,
  `spec/services/containers/mcp_provisioner_tool_install_arm_spec.rb`.
  *Code:* `Containers::Provision#host_config`, `Containers::ProvisionForChat#host_config`,
  `Containers::McpProvisioner#create_hardened_tool_sidecar_container`.

- [x] **CONTAINER-RUNTIME-062** — When CodeGraph configures Claude Code in a
  hardened agent container, it SHALL honor `CLAUDE_CONFIG_DIR` and write the
  effective global MCP configuration in the existing writable private Claude
  directory. The image smoke acceptance SHALL execute that setup under the
  production automatic-target command, writable config mounts, read-only
  rootfs, non-root user, dropped-capability, and no-new-privileges contract,
  then inspect the CodeGraph MCP entry. A setup failure SHALL remain explicit
  while normal agent execution continues without the optional integration.
  *Tests:* `scripts/test-agent-image.sh`,
  `spec/services/containers/token_optimization_spec.rb`.
  *Code:* `docker/agent/Dockerfile`, `Containers::TokenOptimization`.

- [x] **CONTAINER-RUNTIME-060** — Trusted ownership, credential-directory,
  sealing, and firewall setup SHALL execute with bounded temporary root
  privileges on the owning backend. Setup SHALL use absolute trusted executable
  paths and clear inherited container environment values before execution,
  including loader and shell startup variables. Missing inspection data,
  exhausted deadlines, failed commands, and unavailable exit status SHALL fail
  explicitly without logging command arguments or inherited environment values.
  *Tests:* `spec/services/containers/exec_trusted_setup_spec.rb`,
  `spec/services/network_policy_spec.rb`.
  *Code:* `Containers::ExecTrustedSetup`, `NetworkPolicy.apply_firewall_rules`.

- [x] **CONTAINER-RUNTIME-061** — A restricted remote run SHALL fail closed
  when its firewall or required egress gateway cannot be established, including
  in the operating development environment. Cleanup SHALL preserve the failure
  and remove only the run's resources. Open-network intents SHALL retain their
  explicit policy, and existing local development compatibility SHALL remain.
  *Tests:* `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/services/containers/provision_spec.rb`.
  *Code:* `ExecutionRunners::LocalDockerRunner`, `Containers::Provision`.

- [x] **CONTAINER-RUNTIME-048** — When a failed workflow retains its Docker
  environment for diagnostics, retention SHALL reserve its container and
  workspace volumes against cleanup before a bounded stop on the recorded
  backend, confirm the stopped state through a fresh lookup, tolerate an
  already-stopped container, and reject active runs. Failed stops SHALL restore
  this reservation's previous expiry without overwriting newer ownership or
  retention changes, and propagate failure without reporting success.
  *Tests:* `spec/temporal/activities/retain_container_activity_spec.rb`.
  *Code:* `Activities::RetainContainerActivity`.

- [x] **CONTAINER-RUNTIME-049** — When a local Unix-socket Docker daemon and
  Linux host report identical total memory, capacity admission SHALL cap its
  Docker-derived available-memory budget by nonnegative Linux `MemAvailable`
  before applying its spike reserve. Missing or mismatched host data SHALL
  preserve the Docker budget; remote/Swarm capacity SHALL NOT use the control
  plane's local host data.
  *Tests:* `spec/services/containers/backends/local_docker_spec.rb`,
  `spec/services/capacity/docker_snapshot_spec.rb`.
  *Code:* `Containers::Backends::LocalDocker#system_info`, `Capacity::DockerSnapshot`.

- [x] **CONTAINER-RUNTIME-001** — When an agent run is provisioned without an
  explicit `worktree_path`, the system SHALL use a per-run Docker named volume
  for `/workspace` so the repository clone happens inside the container. When a
  distinct host `worktree_path` is supplied explicitly, the system SHALL treat
  it as a legacy bind-mount compatibility path. A persisted container working
  directory of `/workspace` SHALL retain named-volume semantics across queue
  checks, provisioning retries, and reconnection.
  *Tests:* `spec/services/containers/provision_spec.rb`,
  `spec/models/agent_run_spec.rb`
  *Code:* `Containers::Provision`, `AgentRun#provision_execution_environment`

- [x] **CONTAINER-RUNTIME-002** — When Paid resolves Docker host placement for
  a new run, the system SHALL record explicit or preferred host-selection
  metadata, and capacity-aware preferred placement SHALL leave `container_host`
  blank until queue scheduling selects and provisions a real backend resource.
  *Tests:* `spec/requests/agent_runs_spec.rb`,
  `spec/services/containers/backend_scheduler_spec.rb`
  *Code:* `Containers::ResolveHostForRun`, `Containers::BackendScheduler`

- [x] **CONTAINER-RUNTIME-003** — When a run has been admitted to a host but no
  concrete backend resource has yet recorded `container_host`, the system SHALL
  attribute per-host capacity accounting, agent container protection and
  workspace-volume cleanup to `external_metadata["planned_container_host"]`.
  The orphan sweep SHALL protect containers for running and claimed runs on
  that backend during provisioning. A recorded host SHALL take precedence.
  The sweep SHALL log the backend, run ID and reason for orphan removal.
  *Tests:* `spec/services/capacity/run_admission_spec.rb`,
  `spec/jobs/process_run_queue_job_spec.rb`,
  `spec/jobs/docker_orphan_cleanup_job_spec.rb`,
  `spec/models/agent_run_spec.rb`
  *Code:* `AgentRun.capacity_inflight_for_host`, `AgentRun#workspace_volume_host`,
  `DockerOrphanCleanupJob`

- [x] **CONTAINER-RUNTIME-004** — When an agent run needs project service
  containers, the system SHALL record `service_container_ids` before container
  startup, provision or reuse the services on the selected backend/network,
  inject per-service environment variables into the run, and stop services only
  after no in-flight runs still reference them.
  Removing a project configuration link SHALL NOT hide an existing consumer
  from cleanup's reference count. Counts SHALL remain account-scoped.
  *Tests:* `spec/services/containers/service_provisioner_spec.rb`
  *Code:* `Containers::ServiceProvisioner`

- [x] **CONTAINER-RUNTIME-042** — When reconciliation finds a running service
  container whose Docker-reported image differs from its persisted requested
  image, or a PostgreSQL service still configured with an old Paid default, it
  SHALL report the runtime/configuration drift and an operator remediation
  path; it SHALL not stop, delete, or replace the container, so a stateful
  service's persisted data and tenant-selected configuration remain intact.
  *Tests:* `spec/jobs/service_container_reconciliation_job_spec.rb`.
  *Code:* `ServiceContainerReconciliationJob`.

- [x] **CONTAINER-RUNTIME-005** — When Paid collects Docker capacity for a
  backend, the system SHALL classify visible usage into Paid control-plane,
  Paid agent, Paid service-container, and other-Docker buckets, cache the
  snapshot briefly, and degrade conservatively when daemon reads or container
  sampling fail. Missing or non-map Docker stats, required metrics, or malformed
  required numeric metrics SHALL be explicit per-container sampling failures
  that retain classification/counting and deny an available-memory budget rather
  than representing unknown memory as zero; measured zeros and optional metrics
  SHALL remain valid observations.
  A failed sample MAY be excluded only when a bounded independent inspection
  confirms that exact container is absent or stopped. Unknown or still-running
  containers SHALL retain degraded sampling, and newly started containers SHALL
  continue to invalidate the observation. An excluded container that is running
  again at the final inventory check SHALL also invalidate the observation.
  Supported Docker/Excon transport failures and unexpected collection failures
  SHALL return the existing cached/degraded observation without rescue-time
  exception-constant failures masking the original error.
  *Tests:* `spec/services/capacity/docker_snapshot_spec.rb`
  *Code:* `Capacity::DockerSnapshot`

- [x] **CONTAINER-RUNTIME-006** — When auto run-concurrency mode is enabled,
  the system SHALL combine the Docker snapshot budget with hard host, user,
  project, and create-PR ceilings; degraded snapshot paths SHALL fall back
  conservatively, and sampling-budget exhaustion SHALL deny that admission
  attempt instead of optimistic overcommit.
  *Tests:* `spec/services/capacity/run_admission_spec.rb`,
  `spec/jobs/process_run_queue_job_spec.rb`
  *Code:* `Capacity::RunAdmission`

- [x] **CONTAINER-RUNTIME-090** — When host admission evaluates a fresh
  capacity snapshot, it SHALL keep observed control-plane/service overhead and
  its bounded spike margin distinct from finite scheduler-owned pending
  execution reservations. It SHALL subtract a waiting reservation's reviewed
  profile only in that reservation's backend host scope, exclude only the
  candidate's own waiting claim, and expose safe pending non-agent diagnostics
  containing owner scope, profile, age, expiry and bounded defer reason. A
  diagnostic SHALL NOT expose source payloads or execution handles. Expiry,
  cancellation, crash recovery and release SHALL remain governed by the
  execution-reservation lifecycle; application status alone SHALL NOT free live
  owned resources.
  *Tests:* `spec/services/capacity/run_admission_spec.rb`.
  *Code:* `Capacity::ExecutionPromises`, `Capacity::RunAdmission`.

- [x] **CONTAINER-RUNTIME-055** — When a supported execution backend supplies
  a fresh, bounded physical backing-storage observation at or below the
  documented 5 GiB reserve, normal execution admission (including provisioning
  and image-build consumers) SHALL defer new work with the named
  `backing_storage_reserve_exhausted` reason, a one-minute recheck, safe scope,
  available-byte and timestamp evidence, and an operator action. The local
  backend SHALL measure only an explicitly configured probe whose supported
  mount metadata identifies the selected daemon root's empty measurement child
  as the source for that probe path, after matching its configured daemon root
  to that daemon's `DockerRootDir`. When kernel and daemon root namespaces
  differ, the backend SHALL require the selected daemon's inspection of this
  container to attest the exact bind source, target and read-only mode, plus
  a read-only kernel mount at that target. Container identity and hostname
  SHALL match; absent or mismatched inspection SHALL not authorize a probe.
  Provenance reads SHALL be bounded. It SHALL decode single-backslash octal path
  escapes from kernel mountinfo before matching the source or target; supported
  local deployment configuration
  SHALL mount only that child directory read-only, not the Docker data-root
  tree, and configure the probe to use it. Absent, unverified,
  wrong-filesystem, remote-mismatched, unavailable, and stale observations SHALL
  remain explicitly distinguishable and SHALL NOT be mistaken for local
  control-plane disk capacity. The guard
  SHALL not change requested-resource
  ceilings or cleanup authority, and SHALL leave cancellation and cleanup
  admission paths available. A local probe SHALL terminate and reap its
  process group within its deadline. Only a nonnegative integer byte
  measurement is known headroom; missing, malformed, or negative measurements,
  including cached evidence, SHALL remain unavailable.
  *Tests:* `spec/services/containers/backends/local_docker_spec.rb`,
  `spec/services/capacity/docker_snapshot_spec.rb`,
  `spec/services/capacity/run_admission_spec.rb`.
  *Code:* `Containers::Backends::Base#backing_storage_observation`,
  `Containers::Backends::LocalDocker#backing_storage_observation`,
  `Capacity::DockerSnapshot`, `Capacity::RunAdmission`.

- [x] **CONTAINER-RUNTIME-007** — The system SHALL define a provider-neutral
  runner interface (`ExecutionRunners::Base`: `provision`, `start`, `running?`,
  `reconnect`, `status`, `cancel`, `cleanup`, `compatible?`, `ping`) whose method names and
  parameters do not reference Docker concepts (no `container_id`, network name,
  bind mount, or `exec`). A runner owns the complete execution environment and
  the watchdog logic (startup, idle, wall-clock, heartbeat, abort-pattern
  detection).
  *Tests:* `spec/services/execution_runners/base_spec.rb`
  *Code:* `ExecutionRunners::Base`

- [x] **CONTAINER-RUNTIME-008** — `ExecutionRunners::RunnerHandle` SHALL be
  JSON-serializable and round-trip losslessly through `to_json` / `from_json`
  (including the `runner_type` symbol) so it can be persisted in a DB column or
  Temporal activity result for recovery after worker restart or failover. The
  system SHALL persist a `runner_handle` jsonb column on `agent_runs` (alongside,
  not replacing, `container_id`/`container_host`) and SHALL provide
  `RunnerHandle.from_record` / `RunnerHandle#to_storage` for DB round-trip.
  *Tests:* `spec/services/execution_runners_spec.rb`
  *Code:* `ExecutionRunners::RunnerHandle`

- [x] **CONTAINER-RUNTIME-009** — The system SHALL define immutable value
  objects (`RunSpec`, `RunnerHandle`, `ExecutionResult`, `NetworkingPolicy`,
  `ServiceDeclaration`, `ExecutionResources`) as `Data.define` structures that
  consolidate the existing `Containers::Provision::Result` patterns and adapt
  `NetworkPolicy::NetworkContract` without Docker-specific identifiers.
  *Tests:* `spec/services/execution_runners_spec.rb`
  *Code:* `ExecutionRunners`

- [x] **CONTAINER-RUNTIME-010** — The system SHALL provide a
  `ExecutionRunners::LocalDockerRunner` that implements `ExecutionRunners::Base`
  as a thin adapter over `Containers::Provision`, translating `RunSpec` to
  `Containers::Provision` calls and `Containers::Provision::Result` /
  `Containers::Provision` errors to `ExecutionResult` / `ExecutionRunners`
  errors, without modifying `Containers::Provision` itself.
  `LocalDockerRunner#reconnect(handle:)` SHALL translate the handle identifier
  back to a Docker container ID and delegate to `Containers::Provision.reconnect`.
  `ExecutionRunners.resolve` SHALL return a `LocalDockerRunner` for all current
  (Docker-only) backends.
  *Tests:* `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/services/execution_runners_spec.rb`
  *Code:* `ExecutionRunners::LocalDockerRunner`, `ExecutionRunners.resolve`

- [x] **CONTAINER-RUNTIME-011** — The system SHALL express workspace storage as
  a provider-neutral `WorkspaceStrategy` (`mode`, `mount_point`, `reference`,
  `writable_dirs`, `heartbeat`) carried on `RunSpec`, so workspace assumptions
  are isolated from Docker volumes and bind mounts. `LocalDockerRunner` SHALL
  translate the `:named_volume` and `:bind_mount` modes to Docker volume and
  bind-mount operations and SHALL own volume-name construction; no
  orchestration code or domain model SHALL construct Docker volume names.
  `AgentRun#cleanup_orphaned_workspace_volume` SHALL delegate to the runner.
  The `writable_dirs` and `heartbeat` fields on the strategy define the
  provider-neutral shape (declarative data + helper) for the writable
  layout and heartbeat observation but are not yet consumed by the
  Docker executor — see CONTAINER-RUNTIME-012 and CONTAINER-RUNTIME-013.
  *Tests:* `spec/services/execution_runners_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/models/agent_run_spec.rb`
  *Code:* `ExecutionRunners::WorkspaceStrategy`,
  `ExecutionRunners::LocalDockerRunner`, `AgentRun#cleanup_orphaned_workspace_volume`

- [D] **CONTAINER-RUNTIME-012** — `LocalDockerRunner` SHALL translate
  `WorkspaceStrategy#writable_dirs` into Docker tmpfs mounts so the
  workload's writable layout is declared via the strategy rather than
  hardcoded in `Containers::Provision#host_config`. Today
  `Containers::Provision#host_config` still hardcodes `/tmp` and
  `/home/agent/.cache` tmpfs entries; the `WritableDir#docker_tmpfs_options`
  helper exists to power this translation when it lands. Pool workspace
  reuse through the runner (`paid-pool-workspace-<id>`) is deferred to
  CONTAINER-RUNTIME-014.
  *Tests:* `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/services/containers/provision_spec.rb`
  *Code:* `ExecutionRunners::LocalDockerRunner#provision`,
  `Containers::Provision#host_config`

- [D] **CONTAINER-RUNTIME-013** — Heartbeat monitoring SHALL be owned by the
  execution runner rather than by callers, so callers never reach into Docker
  host bind mounts or in-container tmpfs mechanics for heartbeat observation.
  Today `WorkspaceStrategy#heartbeat` (`HeartbeatConfig`) is declared on the
  strategy as the provider-neutral shape but is not yet consumed by the
  runner; callers still pass `heartbeat_path:` to `LocalDockerRunner#start`
  and `Containers::Provision#prepare_heartbeat_dir!` / `#cleanup_heartbeat_dir!`
  still own the host temp-dir vs. in-container tmpfs selection.
  *Tests:* `spec/services/execution_runners/local_docker_runner_spec.rb`
  *Code:* `ExecutionRunners::LocalDockerRunner#start`,
  `Containers::Provision#prepare_heartbeat_dir!`

- [D] **CONTAINER-RUNTIME-014** — Pool workspace management SHALL flow through
  the runner interface so a future remote runner can substitute its native
  storage primitive (object storage, ephemeral disk) for the current Docker
  named-volume pool entry (`paid-pool-workspace-<id>`). Today
  `Containers::PoolManager` still constructs the Docker named-volume name
  directly when claiming a pool entry.
  *Tests:* `spec/services/containers/pool_manager_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`
  *Code:* `ExecutionRunners::LocalDockerRunner`, `Containers::PoolManager`

- [x] **CONTAINER-RUNTIME-015** — The system SHALL define an
  `ExecutionRunners::ExecutionStatus` domain object (`state`, `exit_code`,
  `oom_killed`, `memory_limit`) for lifecycle status queries, and
  `ExecutionRunners::Base#status` SHALL return it so callers classify a
  workload as `:running | :exited | :oom_killed | :not_found` without reaching
  into Docker API response shapes. `LocalDockerRunner#status` SHALL translate
  `Containers::Provision#container_status` (running, exit code, OOM flag,
  memory limit) into that object, mapping an unreachable environment to
  `:not_found`.
  *Tests:* `spec/services/execution_runners_spec.rb`,
  `spec/services/execution_runners/base_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/services/containers/provision_spec.rb`
  *Code:* `ExecutionRunners::ExecutionStatus`,
  `ExecutionRunners::Base#status`,
  `ExecutionRunners::LocalDockerRunner#status`,
  `Containers::Provision#container_status`

- [x] **CONTAINER-RUNTIME-016** — When a Temporal activity retries after a
  worker restart or failover, the system SHALL load the persisted
  `RunnerHandle` from the `agent_runs.runner_handle` column and call
  `runner.reconnect(handle:)` / `runner.running?(handle:)` to decide whether to
  reuse a still-running environment or clean up a dead/missing one before
  provisioning fresh. Recovery SHALL work for all states: running (reuse), dead
  (cleanup + reprovision), and missing (no error, clean state, reprovision).
  After a successful compare-and-set clears persisted environment references,
  the in-memory record SHALL acknowledge only those persisted field changes so
  subsequent work can acquire its normal row lock. Unrelated unsaved changes,
  historical telemetry, and a concurrently replaced environment SHALL remain
  intact. Container cleanup SHALL NOT write credential provenance; managed
  credential lifecycle operations own that state.
  A data migration SHALL populate `runner_handle` from existing `container_id` +
  `container_host` so legacy rows are recoverable immediately. The
  `runner_handle` column SHALL also be addable to `container_pool_entries` and
  `service_containers` so pool entries and service containers can store runner
  handles.
  *Tests:* `spec/models/agent_run_spec.rb`,
  `spec/migrations/add_runner_handle_to_execution_tables_spec.rb`
  *Code:* `AgentRun#provision_execution_environment`,
  `AgentRun#provision_via_runner`, `AgentRun#reuse_or_reconcile_via_runner`

- [x] **CONTAINER-RUNTIME-017** — The system SHALL isolate networking policy
  from Docker network implementation by carrying an
  `ExecutionRunners::NetworkingPolicy` (mode `:proxy_restricted`,
  `:subscription_auth`, or `:direct_outbound`; `firewall?` predicate;
  `allow_destinations` array) on `RunSpec` and translating it to Docker
  network + firewall operations only inside `LocalDockerRunner`. A
  `proxy_restricted` policy SHALL map to the restricted Docker network plus
  in-container iptables firewall; `subscription_auth` and `direct_outbound`
  SHALL map to the infrastructure Docker network with no firewall. Proxy URL
  resolution SHALL accept the policy's `restricted?` predicate instead of a
  Docker network name, and `Containers::Provision` SHALL consume the policy
  via a `networking_policy:` constructor argument so the agent-run container
  decision flows from the runner rather than from inside the provisioner.
  *Tests:* `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/services/execution_runners_spec.rb`,
  `spec/services/containers/proxy_url_spec.rb`,
  `spec/services/containers/provision_spec.rb`,
  `spec/services/network_policy_spec.rb`
  *Code:* `ExecutionRunners::NetworkingPolicy`,
  `ExecutionRunners::LocalDockerRunner`,
  `Containers::Provision.networking_policy_for`,
  `Containers::ProxyUrl.resolve`

- [x] **CONTAINER-RUNTIME-018** — The system SHALL define provider-neutral
  remote-execution manifests for the control-plane/runner boundary:
  `ExecutionInputManifest` (derived from `RunSpec`) and
  `ExecutionOutputManifest` (derived from `ExecutionResult` + `AgentRun`).
  The input manifest SHALL carry repository/ref, execution spec,
  prompt/context references, service declarations, and explicit lane refs for
  Git, control-plane API, object storage, and credentials. The output manifest
  SHALL carry result summaries, log references, verification results, durable
  binary artifact references, and git output identity, and SHALL distinguish
  code outputs from durable binary artifacts and structured results. Durable
  binary artifact references SHALL include content type, object-storage key
  and/or URL, and run context (`account_id`, `project_id`, `agent_run_id`).
  Artifact manifests persisted as durable records on the run (e.g.
  `AgentRun#external_metadata["artifact_manifest"]`) SHALL carry storage keys
  without presigned URLs — presigned URLs expire within the SigV4 one-week cap
  and are ephemeral, so durable consumers re-sign from the key. The output
  manifest's binary artifact references SHALL distinguish trusted source lanes
  from agent-authored ones: artifacts from
  `AgentRun#external_metadata["artifact_manifest"]` (persisted by the runner,
  or by interop ingestion — `Api::Projects::ExternalAgentRunsController`
  persists caller-supplied `external_metadata` verbatim via
  `AgentRuns::IngestExternal`) have their storage keys honored only when the
  key lives under the project's own storage namespace
  (`Screenshots::Storage.namespace_prefix`, i.e. `screenshots/<owner>/<repo>/`);
  any other key degrades to URL-only. Artifacts from
  `AgentRun#verification_result["artifacts"]` (written by the agent inside the
  container and persisted as-is by
  `AgentRuns::VerificationResultRecorder`) are untrusted input — only `url`
  survives so a spoofed key under another tenant's prefix cannot be re-signed
  into a working presigned URL by a durable consumer. The run's
  `account_id`, `project_id`, and `agent_run_id` SHALL always be the
  authoritative context (the system already knows the real identity), so an
  artifact-supplied context value can never override the run's identity.
  Secret values SHALL be excluded by construction: credential lanes and
  service declarations may carry only identifiers or env keys, never secret
  payloads or host paths.
  *Tests:* `spec/services/execution_runners_spec.rb`,
  `spec/services/screenshots/container_capture_spec.rb`
  *Code:* `ExecutionRunners::ExecutionInputManifest`,
  `ExecutionRunners::ExecutionOutputManifest`,
  `ExecutionRunners::RunSpec#input_manifest`,
  `ExecutionRunners::ExecutionResult#output_manifest`,
  `ExecutionRunners::ExecutionOutputManifest.build_binary_artifact_refs`

- [x] **CONTAINER-RUNTIME-019** — The system SHALL provide a provider-neutral
  runner conformance suite that drives the complete normal create-PR
  lifecycle — clone, run, log capture, artifact output, result manifest, and
  cleanup — through the `ExecutionRunners` contract with no host-path
  assumptions, deriving its `RunSpec` via `RunSpec.from_agent_run` so every
  runner conforms to the same canonical scenario. The suite SHALL fail a
  runner that requires shared host storage: provisioning the host-path-free
  scenario must succeed, and the persisted `RunnerHandle` plus the input and
  output manifests SHALL carry no host filesystem paths. The suite SHALL
  verify Git is the only code transport (input-manifest Git lane with a
  declarative workspace carrying no host reference) and that durable outputs
  travel on the object-storage and control-plane API lanes. Logs SHALL cross
  the runner boundary as streamed stdout/stderr chunks yielded through the
  `ExecutionRunners::Base#start` block rather than through shared host files.
  The runner contract surface (interface methods, parameters, and value-object
  members) SHALL NOT reference Docker `exec`, bind mounts, shared directories,
  or host-visible workspace paths. `LocalDockerRunner` SHALL pass the suite as
  the baseline without weakening local Docker development (legacy bind-mount
  runs remain a compatibility path outside the conformance scenario), and
  negative controls SHALL prove the suite rejects host-storage-requiring
  runners, handles, manifests, streamed output plumbing, and contract
  surfaces.
  *Tests:* `spec/services/execution_runners/no_shared_filesystem_conformance_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/services/containers/provision_spec.rb`
  *Code:* `app/services/containers/provision.rb`,
  `app/services/execution_runners/base.rb`,
  `app/services/execution_runners/local_docker_runner.rb`,
  `spec/support/no_shared_filesystem_conformance.rb`,
  `spec/support/shared_examples/no_shared_filesystem_conformance.rb`

- [x] **CONTAINER-RUNTIME-020** — The system SHALL carry an
  `ExecutionRunners::NetworkingPolicy#egress_profile` value (`:locked` (default
  for production), `:research`, or `:open`) through `RunSpec` and the
  `ExecutionInputManifest#networking` section so orchestration code can request
  a per-run egress posture without referencing Docker network names, iptables
  rules, or gateway implementation details. The factory methods
  `proxy_restricted`, `subscription_auth`, and `direct_outbound` SHALL default
  the profile to `:locked`; `:research` and `:open` SHALL be selectable via the
  same factory methods. The profile SHALL be exposed via `locked?`, `research?`,
  and `open?` predicates on `NetworkingPolicy` so future enforcement adapters
  can reject unsupported production runs without inspecting implementation
  details. The runner contract surface (interface methods, parameters, and
  value-object members) SHALL remain free of Docker `exec`, bind mounts,
  shared directories, and host-visible workspace paths, and the
  `ExecutionInputManifest`'s networking section SHALL NOT serialize Docker
  bridge names, internal network names, or iptables syntax.
  *Tests:* `spec/services/execution_runners_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/services/containers/provision_spec.rb`
  *Code:* `ExecutionRunners::NetworkingPolicy`,
  `ExecutionRunners::ExecutionInputManifest`,
  `ExecutionRunners::RunSpec`,
  `Containers::Provision.networking_policy_for`

- [x] **CONTAINER-RUNTIME-025** — When an execution runner provisions a
  resource whose kind it can identify (`#resource_kind` present), the system
  SHALL create a provisioning-intent ledger row (status `pending`) recording
  the runner type, resource kind, environment, account, project, run, attempt,
  and ownership tags BEFORE the runner issues the provider create call. When the
  provider create call succeeds, the system SHALL capture the provider resource
  identifier on the ledger row (status `created`), and when the runner builds
  the handle it SHALL link the serialized runner handle to the ledger row
  (status `linked`). A runner that cannot identify a resource kind SHALL
  provision without recording a ledger row.
  *Tests:* `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/models/provisioning_intent_spec.rb`,
  `spec/support/shared_examples/execution_runner_contract.rb`
  *Code:* `ExecutionRunners::ProvisioningLedger`,
  `ExecutionRunners::LocalDockerRunner#provision`, `ProvisioningIntent`

- [x] **CONTAINER-RUNTIME-026** — When a runner provisions a resource it SHALL
  apply the stable Paid ownership tags — environment, account, project, run,
  attempt, and resource kind — to the provider resource (Docker labels for the
  Docker runner) so an orphaned resource can be attributed back to its Paid
  origin. When a runner or provider cannot apply tags or list resources
  (`#supports_tagging?` / `#supports_listing?` false), the system SHALL degrade
  explicitly: record the unsupported capability on the ledger row and emit a
  warning instead of failing provisioning.
  *Tests:* `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/support/shared_examples/execution_runner_contract.rb`
  *Code:* `ExecutionRunners::OwnershipTags`,
  `ExecutionRunners::LocalDockerRunner#provision`,
  `Containers::Provision#container_labels`

- [x] **CONTAINER-RUNTIME-027** — When a crash occurs after the provider create
  call returns a resource identifier but before the runner handle is persisted,
  the system SHALL leave enough information for reconciliation: a
  provisioning-intent ledger row in the `created` state carrying the provider
  resource identifier, plus the ownership tags applied to the live resource.
  Reconciliation SHALL be able to locate the orphaned resource by ledger row or
  by ownership tag without the persisted runner handle.
  *Tests:* `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/models/provisioning_intent_spec.rb`
  *Code:* `ExecutionRunners::ProvisioningLedger`,
  `ProvisioningIntent`

- [x] **CONTAINER-RUNTIME-035** — The runner contract SHALL expose
  provider-neutral resource reconciliation hooks for externally managed primary
  execution environments: listing resources by stable Paid ownership tags when
  the runner supports provider-side listing, and cleaning up a discovered
  resource by provider identifier without requiring a previously persisted
  runner handle. A runner whose platform already has a legacy janitor path MAY
  disable broad tag sweeps while still supporting direct cleanup of a known
  orphan resource.
  *Tests:* `spec/services/execution_runners/base_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/jobs/execution_resource_reconciliation_job_spec.rb`
  *Code:* `ExecutionRunners::Base`, `ExecutionRunners::ManagedResource`,
  `ExecutionRunners::LocalDockerRunner`,
  `ExecutionRunners::ResourceReconciler`

- [x] **CONTAINER-RUNTIME-036** — A periodic reconciliation process SHALL:
  1. enqueue cleanup for crash-window provisioning intents whose provider
  resource exists without a linked runner handle;
  2. when the runner supports tag reconciliation, discover provider resources
  carrying stable Paid ownership tags whose `paid.run_id` has no corresponding
  active `AgentRun`; and
  3. retry transient cleanup failures from a durable database-backed queue with
  backoff until cleanup succeeds or an operator intervenes. The scheduled job
  SHALL also reconcile due `ExecutionResource` environment cleanup records from the legacy
  ledger, without replacing the newer provisioning-intent cleanup queue.
  Active owners, retention holds and future retry deadlines SHALL be preserved.
  Legacy retries SHALL revalidate provider, resource state and ownership under
  the owner lock, use the recorded container identity when direct references
  were cleared, and refuse conflicting current container identities. They SHALL
  skip busy owners without waiting, preserve durable failure backoff and limit
  each pass to 25 attempts. A modern
  discovery failure SHALL NOT suppress legacy retries or become a successful
  job result; job deadline exceptions SHALL stop processing.
  *Tests:* `spec/jobs/execution_resource_reconciliation_job_spec.rb`,
  `spec/models/execution_resource_cleanup_spec.rb`
  *Code:* `ExecutionResourceCleanup`,
  `ExecutionRunners::ResourceReconciler`,
  `ExecutionResourceReconciliationJob`

- [x] **CONTAINER-RUNTIME-037** — The repository SHALL document the external
  resource failure-window matrix covering provision, start, cancellation,
  timeout, completion, crash, orphan discovery, and cleanup retry behavior, and
  SHALL reference that matrix as conformance input for the runner conformance
  suite tracked by `#3347`.
  *Tests:* documentation-only acceptance; referenced from the conformance suite
  issue and LID docs
  *Code:* `docs/intent/container-runtime/external-resource-failure-matrix.md`

- [x] **CONTAINER-RUNTIME-038** — The repository SHALL document how to
  implement and review a future second execution runner without relying on
  Docker-specific tribal knowledge. The documentation SHALL name the shared
  runner contract and domain objects (`RunSpec`, `RunnerHandle`,
  `ExecutionResult`, `ExecutionStatus`, networking/workspace/service/resource
  shapes), the registration points (`ExecutionRunners.resolve`,
  `ExecutionRunners.for_type`, and reconciliation registration), the shared
  contract and no-shared-filesystem conformance coverage a new runner must
  pass, the existing in-memory fake/test runner path (`ContractRunner`) for
  optional spikes, the control-plane-to-runner ownership split, and the
  step-by-step author/reviewer workflow for registration, compatibility
  validation, handle-based recovery, and closeout. The documentation SHALL
  also call out the current Docker-specific leaks that still remain.
  The documentation SHALL also state explicitly that the historical
  execution-runner `RDR-054` issue label no longer maps to the current
  `docs/rdrs/RDR-054-prompt-assembly-service.md`.
  *Tests:* documentation-only acceptance
  *Code:* `docs/intent/container-runtime/runner-authoring-guide.md`,
  `docs/intent/container-runtime/container-runtime-design.md`
- [x] **CONTAINER-RUNTIME-021** — The system SHALL persist an `AgentImage`
  registry record that represents the immutable production identity of an
  agent container image as `(account_id, registry, repository, digest,
  architecture)`. Identity fields (`name`, `tag`, `registry`, `repository`,
  `digest`, `architecture`, `account_id`, `built_at`) SHALL be immutable after
  creation: a new build produces a new digest, which is a new row. The digest
  SHALL be accepted as a 64-character hex sha256, optionally prefixed with
  `sha256:`, and SHALL be stored canonicalized as `sha256:<hex>` so both input
  forms resolve to one identity and every emitted reference is a valid OCI
  digest reference.
  Local development and single-backend deployments SHALL continue to use the
  literal `paid-agent:latest` reference; the registry is the system of record
  for what image actually runs in production, not the
  `Containers::ImageResolver::BASE_IMAGE` constant.
  *Tests:* `spec/models/agent_image_spec.rb`
  *Code:* `AgentImage`

- [x] **CONTAINER-RUNTIME-022** — The `AgentImage` record SHALL support a
  status state machine with three values: `active` (schedulable),
  `deprecated` (still runnable but superseded, retained for rollback), and
  `blocked` (excluded from future scheduling, retained for audit and to
  explain prior run outcomes). Transitions SHALL be idempotent:
  `active -> deprecated -> blocked` and `active -> blocked` are allowed,
  re-applying the same transition SHALL NOT re-stamp the timestamp or
  replace the recorded reason. The `AgentImage` record SHALL never be
  deleted; historical records are retained for audit and rollback.
  *Tests:* `spec/models/agent_image_spec.rb`
  *Code:* `AgentImage#deprecate!`, `AgentImage#block!`, `AgentImage#schedulable?`

- [x] **CONTAINER-RUNTIME-023** — The `AgentImage` registry SHALL enforce
  uniqueness on the immutable production identity `(account_id, registry,
  repository, digest, architecture)`. The same digest on a different
  architecture SHALL be a separate image record (multi-arch images are
  registered as one row per architecture). The same identity MAY be
  recorded independently by different accounts. The `provenance` and
  `metadata` jsonb fields SHALL be mutable so late-arriving build
  metadata and runbook links can be added without affecting the
  immutable identity, and their changes SHALL be tracked (logidze) so mutable
  provenance/metadata edits and lifecycle transitions leave an audit trail of
  who changed what and when.
  *Tests:* `spec/models/agent_image_spec.rb`
  *Code:* `AgentImage`, `idx_agent_images_identity`

- [x] **CONTAINER-RUNTIME-024** — The `AgentImage` record SHALL expose
  scheduling-relevant query scopes: `AgentImage.active` /
  `AgentImage.schedulable` (only `active` rows), `AgentImage.deprecated`,
  `AgentImage.blocked`, and `AgentImage.historical` (the
  `deprecated`+`blocked` union for audit and rollback). A partial index
  over non-active rows SHALL keep audit queries fast as the active set
  grows, and a `(account_id, name, architecture)` lookup index SHALL
  support the (profile, architecture) scheduling decision.
  *Tests:* `spec/models/agent_image_spec.rb`
  *Code:* `AgentImage.active`, `AgentImage.schedulable`,
  `AgentImage.historical`, `idx_agent_images_inactive`,
  `idx_agent_images_profile_arch`

- [x] **CONTAINER-RUNTIME-025** — Capacity admission SHALL enforce aggregate
  requested CPU, memory, and disk ceilings globally and per selected backend,
  using provider-neutral execution resource specs rather than Docker-only
  fields, and SHALL return a named denial reason naming the constrained scope
  and resource dimension.
  *Tests:* `spec/services/capacity/run_admission_spec.rb`,
  `spec/jobs/process_run_queue_job_spec.rb`,
  `spec/services/metrics/prometheus_collector_spec.rb`
  *Code:* `Capacity::RunAdmission`, `Capacity::RequestedResources`,
  `Capacity::InfrastructureLimits`, `Metrics::PrometheusCollector`

- [x] **CONTAINER-RUNTIME-026** — Capacity admission SHALL enforce global,
  per-account, and per-project provisioning-rate limits over a configured time
  window, returning a named denial reason and a next-eligible timestamp so the
  queue can park the run until the limit window opens again.
  *Tests:* `spec/services/capacity/run_admission_spec.rb`,
  `spec/jobs/process_run_queue_job_spec.rb`
  *Code:* `Capacity::RunAdmission`, `Capacity::ProvisioningRateWindow`,
  `ProcessRunQueueJob`

- [x] **CONTAINER-RUNTIME-027** — The provider-neutral execution resource spec
  SHALL include explicit CPU, memory, disk, architecture, and timeout request
  fields on `ExecutionResources`, and the system SHALL reject a run whose
  requested per-execution resources exceed the configured infrastructure maxima
  before provisioning starts. The contract SHALL support named presets
  (`small`, `standard`, `large`) that expand to explicit tuples before the
  runner receives the spec, and Docker-specific resource keys SHALL stay out of
  the runner contract.
  *Tests:* `spec/services/execution_runners_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/services/capacity/run_admission_spec.rb`
  *Code:* `ExecutionRunners::ExecutionResources`,
  `ExecutionRunners::RunSpec`, `Capacity::RunAdmission`

  Host memory defaults SHALL be configurable per account and host. Candidate
  admission SHALL resolve explicit workload values or named presets before the
  host default, falling back to the user setting when the host has no default.
  Missing dimensions in partial requests SHALL inherit their defaults. The
  winning request SHALL be recorded before workflow dispatch and reused by
  provisioning and reservations despite subsequent host configuration changes.
  In auto memory mode, a recorded default-derived request SHALL continue to use
  a learned workload-profile memory limit; an explicit workload request SHALL
  remain fixed.
  Changing defaults SHALL NOT resize admitted or running work. Spend timestamps
  SHALL remain conditional on successful workflow dispatch.
  *Tests:* `spec/services/capacity/requested_resources_spec.rb`,
  `spec/models/docker_host_spec.rb`, `spec/requests/docker_hosts_spec.rb`,
  `spec/jobs/process_run_queue_job_spec.rb`,
  `spec/services/technical_prerequisites/execution_admission_spec.rb`

- [x] **CONTAINER-RUNTIME-028** — The system SHALL expose a coarse,
  provider-neutral networking intent vocabulary on
  `ExecutionRunners::NetworkingPolicy` with six intents:
  `:no_outbound` (air-gapped; loopback + DNS only),
  `:proxy_only` (Paid secrets proxy + DNS),
  `:git_plus_proxy` (adds GitHub CIDR ranges),
  `:approved_services` (adds service container IPs — the default
  restricted behavior for API-key LLM runs),
  `:model_direct` (provider CLI reaches upstream APIs), and
  `:explicit_internet` (operator opt-in full egress). The three legacy
  factories (`:proxy_restricted`, `:subscription_auth`, `:direct_outbound`)
  SHALL remain valid constructors and normalize to their canonical
  intent via `#canonical_mode`. `LocalDockerRunner` SHALL translate each
  intent to a Docker network + firewall shape that matches the RDR-062
  mapping table (`:no_outbound` omits both proxy and GitHub allow rules;
  `:proxy_only` allows the proxy but not GitHub; `:approved_services` is
  the previous restricted behavior; the two unrestricted intents use the
  infrastructure Docker network with no firewall). The abstract
  `ExecutionRunners::Base` SHALL declare `supports_policy?(policy)` so a
  concrete runner can advertise which intents its native egress primitives
  can implement, and `LocalDockerRunner.compatible?` SHALL call
  `supports_policy?` to reject unsupported specs before any provision
  attempt. `ExecutionRunners::ContractRunner` SHALL provide a configurable
  in-memory implementation whose supported intent set is declared at the
  class level (narrowed via the `ContractRunner.supporting` factory, which
  returns a subclass) so `.supports_policy?`, `.compatible?`, and
  `#provision` all consult the same source and the runner contract specs
  can assert that capability mismatches surface in `.compatible?` rather
  than silently downgrading.
  *Tests:* `spec/services/execution_runners_spec.rb`,
  `spec/services/execution_runners/base_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/services/execution_runners/contract_runner_spec.rb`,
  `spec/services/network_policy_spec.rb`,
  `spec/services/containers/proxy_url_spec.rb`
  *Code:* `ExecutionRunners::NetworkingPolicy`,
  `ExecutionRunners::Base`,
  `ExecutionRunners::LocalDockerRunner`,
  `ExecutionRunners::ContractRunner`,
  `NetworkPolicy.apply_firewall_rules`,
  `NetworkPolicy.build_firewall_script`,
  `NetworkPolicy.contract_for_policy`,
  `Containers::ProxyUrl.resolve`

- [x] **CONTAINER-RUNTIME-029** — When a container is provisioned for a run
  that may use an OpenCode-engine CLI (OpenCode, or its fork Kilocode), the
  system SHALL size that CLI's data tmpfs (`/home/agent/.local/share/opencode`
  / `/home/agent/.local/share/kilo`) at 256MB so a long agent attempt's
  SQLite state (db + WAL) and file snapshots do not exhaust it — once the
  tmpfs is full, every subsequent CLI start in that container fails at
  startup on `PRAGMA wal_checkpoint` (tmpfs ENOSPC; reproduced for both
  CLIs against `paid-agent:latest`). The image build SHALL validate and retain
  the SQLite database file produced by its contract-owned Kilocode CLI version
  so provisioning can seed that database into the runtime tmpfs.
  *Tests:* `spec/services/containers/provision_spec.rb`.
  *Code:* `Containers::Provision` tmpfs configuration.
- [x] **CONTAINER-RUNTIME-032** — The system SHALL persist a durable
  `execution_resources` ledger for agent execution resources so cleanup state
  survives workflow retries, janitor retries, and direct provider drift. A
  successful provision SHALL upsert an `environment` ledger row for the run
  containing the provider identity (`runner_type`, `host`, `identifier`), the
  serialized `runner_handle`, and the opaque `workspace_ref`. Cleanup SHALL
  transition the row to `cleanup_pending` before provider cleanup starts,
  record durable failure metadata (`cleanup_attempts`, `next_cleanup_at`,
  `last_cleanup_error`, `last_cleanup_error_class`, `last_cleanup_failed_at`)
  when cleanup fails, and mark the row `cleaned` when cleanup completes.
  *Tests:* `spec/jobs/agent_run_resource_janitor_job_spec.rb`,
  `spec/services/execution_resources/reconcile_spec.rb`
  *Code:* `ExecutionResource`,
  `AgentRun#cleanup_container`,
  `AgentRunResourceJanitorJob`

- [x] **CONTAINER-RUNTIME-033** — Reconciliation SHALL compare ledger rows with
  runner/provider state when the provider supports tag/list inventory, and
  SHALL degrade to handle-based cleanup with `reduced_confidence` when it does
  not. The reconciliation matrix SHALL cover:
  active-ledger/provider-missing when the owning agent run is finished (or
  unauthenticated) (mark cleaned — the listing gap is authoritative because
  no live container is expected to be hanging on to the identifier),
  active-ledger/provider-missing when the owning agent run is still in
  progress (mark reconciled with `reduced_confidence` and leave the row
  active so a transient listing gap cannot sever the live link between a
  running agent and its container),
  provider-tagged/no-active-ledger orphans for missing or finished runs
  (adopt into the ledger and clean up),
  cleanup-pending/provider-present (retry cleanup with durable backoff), and
  provider-cannot-list (use the persisted `runner_handle` only and surface
  reduced confidence). Existing Docker janitors SHALL remain active during the
  migration.
  *Tests:* `spec/services/execution_resources/reconcile_spec.rb`,
  `spec/config/good_job_configuration_spec.rb`
  *Code:* `ExecutionResources::Reconcile`,
  `ExecutionResourceReconciliationJob`,
  `ExecutionRunners::Base`,
  `ExecutionRunners::LocalDockerRunner`

- [x] **CONTAINER-RUNTIME-030** — When a remote Docker host is registered
  through the guided setup wizard, the system SHALL default and verify the
  host's required networks against the same names the runtime network
  contract actually uses: `NetworkPolicy::NETWORK_NAME` (`paid_agent`) for
  the primary/restricted network, and a distinct `required_infra_network_status`
  tracking `NetworkPolicy::INFRA_NETWORK_NAME` (`paid_internal`) for
  unrestricted subscription-auth/direct-outbound runs. `DockerHost#placement_ready?`
  and the unrestricted placement relation SHALL require both networks to be
  `"ready"`, while restricted/proxy placement SHALL continue to admit hosts
  whose `paid_agent` network is ready even when `paid_internal` is still
  pending — closing the gap where the setup UI defaulted to an unused
  `"paid-agents"` name and never checked `paid_internal` at all, without
  regressing restricted-only remote placement.
  *Tests:* `spec/models/docker_host_spec.rb`, `spec/requests/agent_runs_spec.rb`, `spec/services/docker_hosts/setup_action_runner_spec.rb`, `spec/services/docker_hosts/setup_guide_spec.rb`.
  *Code:* `DockerHost`, `Containers::ResolveHostForRun`, `Projects::AgentRunsController`, `DockerHosts::SetupActionRunner`, `DockerHosts::SetupGuide`.
- [x] **CONTAINER-RUNTIME-056** — When a remote setup callback or dry-run
  probe executes, the system SHALL retain its container until its exit status
  is read, verify the step only for a reported zero exit status, and explicitly
  clean up after success or failure. Missing containers or exit statuses SHALL
  remain failures. Setup feedback and recorded failures SHALL display the
  message from Docker JSON error envelopes without the envelope, and preserve
  plain-text errors.
  Callback probes SHALL accept only HTTP(S) health URLs without embedded
  credentials, use `/up` for a base URL, require HTTP 200, and bound their
  connection and total request time. Repeating authorized network creation
  SHALL verify an existing network instead of invalidating a healthy host.
  *Tests:* `spec/services/docker_hosts/setup_action_runner_spec.rb`.
  *Code:* `DockerHosts::SetupActionRunner`.

- [x] **CONTAINER-RUNTIME-057** — When an operator submits a remote Docker
  setup helper, the system SHALL show success or failure feedback beside the
  originating helper controls, target that feedback on redirect, and expose
  success as a status and failure as an alert without rendering external text
  as HTML. One-time server private keys SHALL remain limited to their immediate
  response with cache prevention, including exclusion from Turbo history snapshots.
  Browser Back restoration SHALL NOT redisplay the private key.
  Browser submissions SHALL display that response
  rather than discard it through a redirect-only Turbo submission.
  Every editable setup input SHALL have an associated label. Docker hosts SHALL be
  discoverable as Docker Hosts through Operations on desktop and mobile. Setup and inventory
  SHALL fit phone viewports while retaining access to overflowing table columns.
  *Tests:* `spec/requests/docker_hosts_spec.rb`,
  `spec/requests/navigation_spec.rb`, `spec/system/docker_hosts_management_spec.rb`.
  *Code:* `DockerHostsController`, `app/views/docker_hosts/setup.html.erb`,
  `app/views/docker_hosts/_setup_feedback.html.erb`.

- [x] **CONTAINER-RUNTIME-031** — When a contract-owned CLI install block in
  the agent image fails a post-install Oh My Pi assertion, the Dockerfile
  SHALL identify which check failed and print enough local diagnostic state to
  act on the failure without rerunning interactively. For the Oh My Pi block,
  the image SHALL install the contract-pinned Bun release with checksum
  verification and SHALL select the baseline `amd64` Bun asset when AVX2 is
  unavailable, so the install path stays compatible with older runners.
  The image SHALL also distinguish: missing `omp` on `PATH`, a
  non-executable `omp` launcher, and a Bun version mismatch after install.
  The agent-image workflow SHALL allow 90 minutes for a cold rebuild so a
  contract update can complete every installation layer and both smoke suites.
  *Tests:* `spec/config/agent_image_build_script_spec.rb`.
  *Code:* `docker/agent/Dockerfile`, `.github/workflows/agent-image.yml`.

- [x] **CONTAINER-RUNTIME-032** — The system SHALL expose supporting service
  containers (Postgres, Redis, Selenium/Chromium) through the runner
  boundary rather than requiring orchestration code to call
  `Containers::ServiceProvisioner` directly. `ExecutionRunners::Base` SHALL
  declare `#provision_services`/`#cleanup_services`; `LocalDockerRunner`
  SHALL implement them as delegates to `Containers::ServiceProvisioner`,
  preserving its existing reference counting and per-run database isolation.
  `RunSpec#services` SHALL be populated with provider-neutral
  `ExecutionRunners::ServiceDeclaration` values (`name`, `image`, `port`,
  `env`, `type`) captured at provisioning time on the agent run and reused for
  later manifest generation; when no persisted snapshot exists, the system MAY
  reconstruct them from the already-provisioned `ServiceContainer` rows
  without issuing Docker calls.
  *Tests:* `spec/services/execution_runners/base_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/services/containers/service_provisioner_spec.rb`,
  `spec/services/execution_runners_spec.rb`,
  `spec/temporal/activities/provision_services_activity_spec.rb`,
  `spec/temporal/activities/cleanup_services_activity_spec.rb`,
  `spec/integration/execution_runners_service_provisioning_integration_spec.rb`.
  *Code:* `ExecutionRunners::Base`, `ExecutionRunners::LocalDockerRunner`,
  `ExecutionRunners::ServiceDeclaration`, `ExecutionRunners::RunSpec.from_agent_run`,
  `Containers::ServiceProvisioner#service_declarations`,
  `Activities::ProvisionServicesActivity`, `Activities::CleanupServicesActivity`.

- [x] **CONTAINER-RUNTIME-033** — The system SHALL expose `docker_image` MCP
  sidecar provisioning/cleanup through the runner boundary.
  `ExecutionRunners::Base` SHALL declare `#provision_mcp_servers`/
  `#cleanup_mcp_servers`; `LocalDockerRunner` SHALL implement them as
  delegates to `Containers::McpProvisioner`, unchanged from today's stdio
  (`npx`) vs. sidecar (`docker_image`) distinction — stdio MCP servers remain
  agent runtime configuration, not a `ServiceDeclaration`. The provisioner
  SHALL be bound to the backend that owns the run's execution host, so a
  sidecar is created on the same daemon as the agent container instead of the
  process-global default.
  *Tests:* `spec/services/execution_runners/base_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/services/containers/mcp_provisioner_spec.rb`,
  `spec/temporal/activities/provision_mcp_servers_activity_spec.rb`,
  `spec/temporal/activities/cleanup_mcp_servers_activity_spec.rb`.
  *Code:* `ExecutionRunners::Base`, `ExecutionRunners::LocalDockerRunner`,
  `Containers::McpProvisioner`, `Activities::ProvisionMcpServersActivity`,
  `Activities::CleanupMcpServersActivity`.

- [x] **CONTAINER-RUNTIME-034** — The system SHALL expose the Playwright/
  Chromium browser verification container through the runner boundary.
  `ExecutionRunners::Base` SHALL declare `#provision_browser_container`;
  `LocalDockerRunner` SHALL implement it as a delegate to
  `AgentRuns::Verification.call`, unchanged from today's container-ID
  tracking into `agent_run.mcp_sidecar_container_ids` (shared cleanup path
  with MCP sidecars).
  *Tests:* `spec/services/execution_runners/base_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/temporal/activities/provision_browser_container_activity_spec.rb`.
  *Code:* `ExecutionRunners::Base`, `ExecutionRunners::LocalDockerRunner`,
  `AgentRuns::Verification`, `Activities::ProvisionBrowserContainerActivity`.

- [x] **CONTAINER-RUNTIME-040** — When `Containers::ServiceProvisioner`
  creates a service container (Postgres, Redis, or an account-admin
  allowlisted image), the system SHALL always apply `no-new-privileges` and
  drop all Linux capabilities by default. The system SHALL apply a per-image-family
  hardening profile (`HARDENING_PROFILES`, matched by image-name substring
  like `RESOURCE_LIMITS`) that declares whether the root filesystem is
  read-only, the runtime `User`, the Tmpfs mounts for that image's documented
  writable paths, and the minimum capabilities its entrypoint needs back —
  e.g. Postgres's official image publishes a `postgres` user and runs
  correctly without root when `PGDATA` and `/var/run/postgresql` are
  provisioned with `postgres` ownership, so its profile pins `User=postgres`,
  keeps the root filesystem read-only, and adds back
  `CHOWN`/`DAC_OVERRIDE`/`FOWNER`/`SETGID`/`SETUID`. Account admins MAY attach
  a per-service-container override profile under the reserved
  `PAID_SERVICE_HARDENING` key in `ServiceContainer#env` to declare
  `readonly_rootfs`, `user`, `tmpfs`, and `cap_add` for an allowlisted image.
  An image that does not match a known family and does not declare an override
  SHALL fall back to `DEFAULT_HARDENING_PROFILE`: `no-new-privileges`, all
  capabilities dropped, a writable root filesystem preserved for backward
  compatibility with existing allowlisted images, no added capabilities, and
  the image's default user preserved. Account-admin control over which images
  may run at all remains `ServiceContainer#image_in_allowlist`
  (`UserSetting#allowed_service_images`); this spec governs only the runtime
  hardening applied to whichever image that allowlist admits.
  *Tests:* `spec/services/containers/service_provisioner_spec.rb`
  *Code:* `Containers::ServiceProvisioner::HARDENING_PROFILES`,
  `Containers::ServiceProvisioner::DEFAULT_HARDENING_PROFILE`,
  `Containers::ServiceProvisioner#create_docker_container`,
  `Containers::ServiceProvisioner#hardening_profile_for`

- [x] **CONTAINER-RUNTIME-036** — The agent image SHALL install the warden
  security-scanning CLI (`@sentry/warden`) from a version-pinned npm tarball
  whose SHA-256 checksum is verified before install, SHALL install it with
  `--ignore-scripts` and fail the build when `warden --version` does not run,
  and SHALL vendor the upstream FSL-1.1-ALv2 `LICENSE` plus a default
  `warden.toml` under `/opt/warden/`. The image SHALL also ship a
  `warden-scan` wrapper that resolves the scan range inside the container
  (`WARDEN_BASE_SHA` if set, else the merge-base against
  `origin/HEAD`/`origin/main`/`origin/master`, else `HEAD~1`), prefers a
  repo-committed `warden.toml` over the vendored default, and executes
  `warden run <base>..HEAD --fail-on high`.
  *Tests:* `spec/config/agent_image_build_script_spec.rb`,
  `spec/config/toolchain_pins_spec.rb`.
  *Code:* `docker/agent/Dockerfile`, `docker/agent/warden/LICENSE`,
  `docker/agent/warden/warden.toml`, `docker/agent/scripts/warden-scan`,
  `ToolchainPins.warden_group`, `scripts/test-agent-image-inner.sh`.

- [x] **CONTAINER-RUNTIME-041** — The system SHALL define a minimal,
  provider-neutral runner capability vocabulary containing exactly the
  capabilities Paid currently relies on for execution placement:
  `host_paths`, `service_containers`, `browser_sidecar`, `streaming_logs`,
  `direct_exec`, `persistent_workspace`, `architecture_x86_64`,
  `architecture_arm64`, and `arbitrary_disk`. Runner implementations SHALL
  declare a set of these symbols on the runner contract rather than exposing
  ad hoc booleans per call site.
  *Tests:* `spec/services/execution_runners_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`
  *Code:* `ExecutionRunners::CapabilitySet`,
  `ExecutionRunners::CapabilityRequirements`,
  `ExecutionRunners::Base`,
  `ExecutionRunners::LocalDockerRunner`

- [x] **CONTAINER-RUNTIME-042** — The system SHALL derive a run's required
  runner capabilities from local execution intent before provisioning using
  deterministic inputs only: workspace mode / worktree path, service
  declarations, verification-enabled browser use, requested architecture, and
  requested disk. This derivation SHALL be fast and SHALL NOT make provider API
  calls.
  *Tests:* `spec/services/execution_runners_spec.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`
  *Code:* `ExecutionRunners::CapabilityRequirements`,
  `ExecutionRunners::RunSpec`

- [x] **CONTAINER-RUNTIME-043** — Before provisioning starts, the system SHALL
  compare required runner capabilities against the selected runner's declared
  capability set and reject mismatches with a clear error message that names the
  missing capabilities. Queue-time compatibility checks and direct
  runner-compatibility checks SHALL both use this same capability validation so
  a browser-sidecar run can be rejected before any provisioning side effects.
  *Tests:* `spec/services/execution_runners/local_docker_runner_spec.rb`,
  `spec/services/containers/backend_scheduler_spec.rb`
  *Code:* `ExecutionRunners::Base.capability_compatibility_for`,
  `Containers::Provision.compatibility_for`,
  `ExecutionRunners::LocalDockerRunner.compatible?`

- [x] **CONTAINER-RUNTIME-044** — The Docker runner SHALL declare the full
  current Paid capability set for ordinary Docker execution, and capability
  mismatches SHALL be logged for observability with the backend identifier plus
  the available, required, and missing capability symbols.
  *Tests:* `spec/services/execution_runners/local_docker_runner_spec.rb`
  *Code:* `ExecutionRunners::LocalDockerRunner.capabilities`,
  `ExecutionRunners::Base.capability_compatibility_for`

- [x] **CONTAINER-RUNTIME-045** — The repository SHALL define the production-
  readiness dimensions and benchmark capture shape that the shared runner
  contract work tracked by `#3347` must exercise. The dimension catalog SHALL
  cover exactly thirteen lifecycle checks: provision execution, clone fixture
  repository, inject configuration, provide secrets securely, run workload,
  provision service dependencies, retrieve and stream logs, report
  success/failure, handle non-zero exits, enforce timeout, cancel a running
  workload, clean up resources, and demonstrate retry/idempotency. The
  benchmark report SHALL be JSON-ready and include the canonical fixture
  workload identity plus provisioning latency, cold-start latency, execution
  duration, cleanup latency, resource-usage fields, and estimated
  infrastructure-cost fields so different providers can be compared
  programmatically. The existing Docker runner SHALL emit this report from the
  shared no-shared-filesystem conformance baseline.
  *Tests:* `spec/services/execution_runners/conformance_suite_spec.rb`,
  `spec/support/shared_examples/no_shared_filesystem_conformance.rb`,
  `spec/services/execution_runners/local_docker_runner_spec.rb`
  *Code:* `app/services/execution_runners/conformance_suite.rb`,
  `spec/fixtures/execution_runners/conformance_repo/`,
  `docs/intent/container-runtime/runner-conformance-benchmark-methodology.md`

- [x] **CONTAINER-RUNTIME-046** — The repository SHALL document that a native
  `docker build` of `docker/agent/Dockerfile` on some older Docker hosts —
  observed on QNAP Container Station (`Docker Engine 27.1.2-qnap8`) — can fail
  while extracting build-time tarballs (e.g. the pinned Ruby source archive)
  with `tar: ... Cannot change mode to ...: Bad address`. The documented root
  cause SHALL be the glibc >= 2.39 `fchmodat2` syscall that Ubuntu 24.04's
  `tar`/`chmod` now issue for every mode change: when the host kernel or its
  seccomp filter (older `libseccomp`/`runc`) does not recognize `fchmodat2`
  and returns an error other than `ENOSYS`, glibc cannot fall back to the
  legacy `fchmodat` syscall and the chmod call fails outright — a host-level
  incompatibility no `tar` flag on the image side can route around, since
  every glibc-linked chmod call on the image (not just `tar`'s) goes through
  the same syscall. The documented, supported path for affected hosts SHALL
  be building `paid-agent:latest` on an unaffected Docker host and loading it
  onto the affected host with `docker save | docker load` (already the
  verified QNAP walkthrough path for `linux/amd64` image transfer), not a
  native build on the affected host.
  *Tests:* documentation-only acceptance; `spec/config/agent_image_build_script_spec.rb`
  asserts the guide names the `fchmodat2` root cause and the `docker save` /
  `docker load` transfer path.
  *Code:* `docs/guides/remote-docker-setup.md`

- [x] **CONTAINER-RUNTIME-047** — Auto-created `paid_agent` networks SHALL NOT
  be marked Docker-internal when the owning backend is remote, even in
  production, because remote proxy-mode containers must reach
  `PAID_PROXY_EXTERNAL_URL` on the Paid control plane and a Docker-internal
  bridge network blocks that callback. `NetworkPolicy.create_network` (via
  `NetworkPolicy.ensure_network!`) SHALL only apply the production-only
  `Internal: true` / masquerade-disabled config to non-remote backends; the
  in-container firewall continues to provide the egress restriction layer for
  remote proxy-mode runs. `NetworkPolicy.ensure_network!` SHALL additionally
  detect the broken pre-existing state where a `paid_agent` network was
  already created with `Internal: true` on a remote backend, and SHALL raise
  a `NetworkPolicy::Error` instructing the operator to remove the network
  (Docker does not allow toggling `Internal` on an existing network). This
  mirrors the guided setup wizard's
  `DockerHosts::SetupActionRunner#docker_network_create_config`, which never
  applied `Internal` for any backend, and the remote Docker setup guide, which
  documents creating `paid_agent` as non-internal on remote hosts (issue
  `#3545`).
  *Tests:* `spec/services/network_policy_spec.rb`
  *Code:* `NetworkPolicy.create_network`, `NetworkPolicy.ensure_network!`

- [x] **CONTAINER-RUNTIME-050** — When execution-preparation cleanup removes a
  run's environment after a smoke timeout, retry orchestration SHALL confirm
  the persisted environment reference still identifies that same environment
  and live environment state before issuing another smoke command. An
  unavailable or replaced environment SHALL preserve the timeout
  classification and diagnostics, rather than producing a
  `ContainerNotProvisioned` replacement error. Fresh provisioning remains
  limited to the established fallback-recovery policy for a later eligible
  runner; a never-provisioned run remains a distinct error.
  *Tests:* `spec/temporal/activities/run_agent_activity_spec.rb`.
  *Code:* `Activities::RunAgentActivity#run_runner_preflight!`,
  `#container_unavailable_for_fallback?`.

- [x] **CONTAINER-RUNTIME-051** — When the container runtime closes stdin for
  a Codex exec command, it SHALL preserve each planned command argument as a
  separate process argument and redirect stdin from `/dev/null`. Large prompt
  arguments SHALL NOT be escaped into the shell script argument, including
  when the planned command already uses an authentication shell wrapper.
  *Tests:* `spec/services/containers/provision_spec.rb`.
  *Code:* `Containers::Provision#close_stdin_for_codex_exec`.

- [x] **CONTAINER-RUNTIME-052** — When a PostgreSQL service is provisioned
  for an agent run, Paid SHALL create a distinct application role with
  `NOSUPERUSER NOBYPASSRLS CREATEDB CREATEROLE`, make it own the isolated run
  database, and inject only its connection URL. The credential SHALL be stable
  for retries of the same run database, distinct across run databases, and
  independent of the bootstrap password. Role setup failure SHALL prevent
  application URL publication without logging credentials. Cleanup SHALL try
  to remove the run role after its database without deleting other databases.
  *Tests:* `spec/services/containers/service_provisioner_spec.rb`,
  `spec/services/containers/postgres_application_role_spec.rb`.
  *Code:* `Containers::ServiceProvisioner`, `Containers::PostgresApplicationRole`.

- [x] **CONTAINER-RUNTIME-053** — When cancellation tears down an execution
  environment that clears persisted execution references, Paid SHALL reload the
  run before applying its normal terminal cancellation transition, so cleanup
  evidence and concurrent persisted state are retained and cancellation is not
  stranded by dirty in-memory attributes. A clean or already-terminal run SHALL
  remain idempotent, and callers using `skip_status_update` SHALL perform only
  workflow/environment cleanup without a second lifecycle transition.
  *Tests:* `spec/services/agent_runs/cancel_spec.rb`.
  *Code:* `AgentRuns::Cancel`, `AgentRun#cleanup_execution_environment`.

- [x] **CONTAINER-RUNTIME-054** — When execution preparation temporarily
  materializes a provider settings file in a repository, Paid SHALL keep the
  generated target and all preparation snapshot state out of ordinary agent
  commits and pushed pull-request diffs throughout the preparation lifetime.
  Snapshot state SHALL live outside the repository. The runtime SHALL preserve
  and restore an original missing target, tracked file, untracked user file, or
  symlink, including original regular-file bytes and mode, without disabling
  heartbeat configuration. The Git protection SHALL apply to targets that
  physically resolve inside the checkout (including relative and
  symlink-traversed paths); only a plain cached index entry SHALL be flagged,
  with skip-worktree, already-flagged, and unmerged entries left untouched; the
  exclusion append SHALL keep its marker on its own line and record its undo
  state before mutating the exclude file; cleanup SHALL un-flag only a recorded
  cached entry that still carries the flag, and exclusion removal and flag
  restoration SHALL fail explicitly and independently rather than
  short-circuiting each other. Successful execution, command failure, and
  cancellation SHALL retain the existing restoration and explicit
  cleanup-failure behavior. When applying a preparation write fails after the
  target was replaced or part of the run-local Git protection was applied, the
  runtime SHALL roll back the partially applied write — restoring the original
  target bytes, mode, and symlink and removing partial exclusion and index
  changes — before propagating the original failure; an unknown snapshot state
  SHALL be treated as nothing to restore, and a rollback that cannot restore
  SHALL invalidate the container without replacing the original failure,
  including when the rollback exec fails at the connection level.
  *Tests:* `spec/services/containers/provision_spec.rb`.
  *Code:* `Containers::Provision#materialize_preparation_file`,
  `#materialize_script`, `#rollback_partial_preparation`, `#cleanup_script`.

## Opt-in prepared review dependencies

- [x] **CONTAINER-RUNTIME-090** — When an admitted merged-revision native
  closeout check selects a prepared dependency image, Paid SHALL reuse the
  registered image, manifest, provisioning and checkout-verification boundary
  under separate default-off project authority, retaining normal scheduler,
  mapping, target, recipe and cleanup controls.
  *Tests:* `spec/services/review_dependency_images/closeout_selection_spec.rb`.
  *Code:* `app/services/review_dependency_images/closeout_selection.rb`.

Implementation contracts below are covered by
`spec/services/review_dependency_images/`,
`spec/models/review_dependency_build_spec.rb`,
`spec/mcp/tools/manage_review_dependency_image_spec.rb` and the capacity,
cleanup and Temporal activity regression tests. The real operating pilot
remains separately unchecked in CONTAINER-RUNTIME-070.

- [x] **CONTAINER-RUNTIME-064** — When a project owner confirms dependency
  preparation for the Paid pilot, Paid SHALL admit at most one isolated build
  per project/dependency identity, record its finite limits and terminal receipt,
  and retain failed/exhausted attempts without automatic renewal. Scoped calls
  SHALL apply each remaining Docker request budget to their read timeout
  and monotonic request deadline without changing shared connection defaults.
  A shorter inherited read timeout SHALL NOT cut off a valid image commit.
  Preparation SHALL use the `low_priority` queue. A pre-execution capacity deferral or enqueue
  failure SHALL remain unspent and require a new confirmed request
  to requeue. Reconciliation SHALL preserve an unspent deferral's requeue
  eligibility and original failure reason. Queue expiry SHALL use the latest confirmed enqueue time, and
  prior deferral cleanup SHALL NOT prevent expired reservation reconciliation.
  Reservation SHALL serialize with normal queue admission and reserve its
  provisioning-rate permit until execution or release. Memory reservations SHALL
  use each receipt's admitted ceiling, with a conservative configured fallback
  when that value is unavailable. Physical headroom SHALL count a verified running
  build's observed usage toward that ceiling exactly once in both Docker and
  host-memory limits. Queued or unresolved builds and unverified samples SHALL
  retain their full reservation. Path dependencies outside
  the hashed vendor tree SHALL be refused. Unknown or
  insufficient physical storage or memory SHALL defer before resource creation.
- [x] **CONTAINER-RUNTIME-065** — When preparing a review dependency image,
  Paid SHALL execute public source only inside the admitted local container,
  without host mounts, provider credentials or a daemon socket, with a maximum
  of one CPU, 3 GiB RAM, 128 PIDs and 2,700 seconds. A changed approved envelope
  SHALL create a new recipe identity without renewing spent receipts or their
  original deadlines. Before image commit, fresh nonroot native bridge and worker
  lifecycle/boot checks SHALL pass inside the same admitted container and deadline;
  a failure SHALL prevent commit without creating another container or attempt.
  Before repository execution,
  Paid SHALL enforce public HTTP/HTTPS egress, block private/reserved IPv4
  destinations and disable IPv6; enforcement failure SHALL stop the build.
  Loopback and Docker DNS SHALL remain available. Timeout or failure SHALL
  terminate owned work and record cleanup; phase output SHALL be bounded before
  accumulation in the control plane, with partial diagnostics retained on transport
  failure. Unresolved cleanup SHALL retain capacity and block deletion until
  reconciled. A storage-monitor failure or its forced-delete cleanup failure
  SHALL NOT escape terminal finalization: Paid SHALL persist the failed terminal
  status and original execution receipt, retain the consumed attempt without
  automatic retry or budget renewal, and retain sanitized primary-monitor and
  secondary-cleanup errors separately. A concurrent delete or NotFound SHALL
  be idempotent only when an independent lookup proves owned-container absence.
  A deferral before a container creation request SHALL verify cleanup without a
  container lookup; after creation is requested, a missing container handle
  SHALL remain unverified until ownership-bound daemon evidence resolves it.
  No incomplete image SHALL be selectable.
- [x] **CONTAINER-RUNTIME-066** — When registering a prepared review image,
  Paid SHALL require a successful cleaned-up build and the exact published OCI
  artifact, retain its project/input/runtime/recipe identity in AgentImage
  provenance and reject unpublished local IDs as registry manifest digests.
- [x] **CONTAINER-RUNTIME-067** — When a confirmed PR review explicitly selects
  a prepared AgentImage, Paid SHALL enforce tenant/project identity and active
  status, snapshot provenance, use the exact published image through existing
  provisioning and pool matching, and reject revoked or changed provenance.
- [x] **CONTAINER-RUNTIME-068** — After cloning a PR selected for a prepared
  environment, Paid SHALL verify actual image, dependency inputs, Ruby ABI and
  platform, and a bounded nonroot bundle check before provider execution. The
  prepared bundle SHALL remain visible through normal runtime tmpfs mounts and
  a read-only root filesystem. Docker privilege and read-only flags SHALL be
  supplied through HostConfig so the daemon enforces them. A mismatch SHALL stop as unavailable without
  renewing installation or review authority. A source-only head change SHALL remain reusable when all
  dependency inputs match, without reusing an old review result.
- [x] **CONTAINER-RUNTIME-069** — Paid SHALL expose preparation receipts,
  eligible prepared image identities and selected run capability through
  project-authorized operator tools. Preparation SHALL return the persisted
  status and receipt after enqueueing, including updates from inline execution.
  These operations SHALL remain opt-in and
  SHALL NOT enable automatic review defaults, merge, worker adoption or
  acceptance mapping approval.

- [ ] **CONTAINER-RUNTIME-070** — Before enabling an operating pilot review,
  Paid SHALL retain its successful real build, verified cleanup, a fresh nonroot
  matching checkout with actual native/boot test results and the exact published
  OCI identity. Pilot completion SHALL additionally require an authorized
  current-head submitted review before broader use. Private diagnostic evidence
  SHALL remain distinct from operating rollout.

- [x] **CONTAINER-RUNTIME-071** — Confirmed dependency preparation and artifact
  registration SHALL use a separate default-off project guard from review
  selection. Preparation MAY run with review selection disabled, and SHALL NOT
  enable selection as a side effect. Disabling preparation SHALL NOT revoke an
  already registered image's separately authorized review selection.
  *Tests:* `spec/services/review_dependency_images/prepare_spec.rb`,
  `spec/services/review_dependency_images/register_spec.rb`,
  `spec/services/review_dependency_images/selection_spec.rb`.

- [x] **CONTAINER-RUNTIME-072** — The root `docker-compose.yml` dev/test stack
  SHALL be launched only through a guard that resolves its Compose project
  name from the last explicit `-p`, attached `-pNAME`, or `--project-name`
  option in Docker Compose's global-option prefix, else
  the effective `COMPOSE_PROJECT_NAME` (the process environment, then selected
  `--env-file` values or the project `.env`), else a deterministic checkout-scoped default distinct
  from the operating devcontainer and other checkouts. Before invoking Docker
  Compose, the guard SHALL reject a
  resolved name that matches the operating devcontainer's Compose project
  (`paid`) or its implicit rails-app build image (`paid-rails-app`), without
  starting a build, tag, recreate, or cleanup action. An accepted non-default
  name SHALL be forwarded without duplicating the project-name flag.
  *Tests:* `spec/lib/dev_compose_spec.rb`.
  *Code:* `bin/dev-compose`.

- [x] **CONTAINER-RUNTIME-093** — When Compose replaces the Rails devcontainer,
  the remote Docker client TLS directory SHALL retain its contents in a
  dedicated named volume accessible to the devcontainer user. Only the
  Rails service SHALL mount that volume.
  *Tests:* `spec/config/devcontainer_file_spec.rb`.
  *Code:* `.devcontainer/compose.yaml`, `.devcontainer/init-agent-volumes.sh`.

- [ ] **CONTAINER-RUNTIME-073** — When admitting work to a selected backend,
  Paid SHALL apply user manual concurrency and project parallelism to that
  backend's agent and dependency-build reservations only, including its declared
  host aliases, planned-host reservations, and conservative legacy-local rows.
  Unresolved placement SHALL use a known default or fail closed. Fresh execution-runner
  provisioning SHALL retain the admitted host as planned placement, route the
  actual backend through it, and retain unrelated run metadata. Resource ownership
  SHALL be recorded only after successful creation or pool claim. Fresh workflow
  child records SHALL retain the planned host before provisioning, and creation
  retries SHALL preserve existing resource ownership. A fresh child SHALL
  validate its inherited planned host against its actual resolved runner's native
  subscription-auth eligibility before inserting the run. Incompatible placement
  SHALL fail closed rather than route credentials to a different host or silently
  change the admitted host. API-only planning SHALL not require credential mounts
  for a CLI runner it does not execute.
  *Tests:* `spec/services/capacity/run_admission_spec.rb`,
  `spec/models/agent_run_spec.rb`,
  `spec/temporal/activities/create_agent_run_activity_spec.rb`,
  `spec/temporal/workflows/agent_execution_workflow_spec.rb`,
  `spec/temporal/activities/check_run_capacity_activity_spec.rb`,
  `spec/temporal/activities/check_project_run_capacity_activity_spec.rb`,
  `spec/temporal/workflows/git_hub_poll_workflow_spec.rb`,
  `spec/temporal/workflows/feature_orchestration_workflow_spec.rb`,
  `spec/temporal/workflows/parallel_agent_execution_workflow_spec.rb`.
  *Code:* `Capacity::RunAdmission`, `Containers::ResolveHostForRun`, `AgentRun`,
  `Activities::CreateAgentRunActivity`, `Workflows::AgentExecutionWorkflow`,
  `Automation::LabelPolicy`, `Activities::CheckRunCapacityActivity`,
  `Workflows::GitHubPollWorkflow`, `Workflows::FeatureOrchestrationWorkflow`,
  `Workflows::ParallelAgentExecutionWorkflow`.

- [x] **CONTAINER-RUNTIME-074** — When host hardware limits allow work, Paid
  SHALL still enforce tenant owner quotas, account create-PR quotas, deployment
  ceilings, resource budgets, spend limits, and rate limits in their existing
  cross-host scopes, with separate host and policy evidence in admission results.
  *Tests:* `spec/services/capacity/run_admission_spec.rb`.
  *Code:* `Capacity::RunAdmission`.

- [ ] **CONTAINER-RUNTIME-075** — When one host denies hardware admission,
  Paid SHALL retain eligible work for another host for the same owner and
  project in the same bounded scheduler pass, while preserving fairness,
  scope-wide policy exclusions, and atomic host reservations. Settings and
  queue explanations SHALL identify the scope of the binding limit.
  *Tests:* `spec/jobs/process_run_queue_job_spec.rb`,
  `spec/requests/user_settings_spec.rb`,
  `spec/temporal/activities/check_run_capacity_activity_spec.rb`,
  `spec/temporal/activities/detect_labels_activity_spec.rb`,
  `spec/temporal/workflows/git_hub_poll_workflow_spec.rb`.
  *Code:* `ProcessRunQueueJob`, `Capacity::RunAdmission`,
  `UserSettingsController`, `Automation::LabelPolicy`,
  `Activities::CheckRunCapacityActivity`,
  `Workflows::GitHubPollWorkflow`.

- [x] **CONTAINER-RUNTIME-076** — When an owner explicitly confirms a local
  image digest after a commit-response timeout, reconciliation MAY recognize the
  artifact from that same consumed attempt only after verifying complete zero-exit
  native phases, independent container absence, immutable image ownership,
  admitted base/architecture, creation after the recorded failed response, and
  creation within the original execution budget.
  It SHALL retain the original failed status, terminal receipt and completion time
  in the recovery record, record the actor, and never execute or renew the attempt.
  Missing, mismatched, incomplete or late evidence SHALL leave the failure intact.
  Phase evidence SHALL include a SHA-256 digest and an integer output size within
  its original output budget. Artifact layers SHALL extend the admitted base
  layer chain, and its entrypoint SHALL match that base.
  Publication, registration and review selection SHALL retain their separate gates.
  *Tests:* `spec/services/review_dependency_images/reconcile_artifact_spec.rb`.

- [x] **CONTAINER-RUNTIME-077** — Before executing a container command, Paid
  SHALL record argument and exec-environment override counts, total byte sizes
  including string terminators, and largest entry sizes without retaining their
  values in these diagnostics. Exec-environment sizes SHALL describe overrides
  only, without claiming to measure the inherited container environment. The
  standalone text executor SHALL additionally record argument bytes and the final
  child-environment byte size after credential materialization and
  bootstrap-variable removal. Failed command results SHALL retain these sizes for
  runner-attempt diagnostics without claiming kernel argument-limit usage.
  *Code:* `Containers::Provision`, `Containers::StandaloneTextExecutor`,
  `Activities::RunAgentActivity`.
  *Tests:* `spec/services/containers/provision_spec.rb`,
  `spec/services/containers/standalone_text_executor_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`.

- [x] **CONTAINER-RUNTIME-078** — Exit-137 and timeout diagnostics SHALL capture
  container identity, observation time, available lifecycle timestamps, state and
  memory limit before cleanup. Paid watchdog stop requests and their outcomes
  SHALL retain the container identity. Inspection failure SHALL be explicit;
  absence of OOM evidence SHALL NOT identify an external killer or prove OOM.
  Watchdog events SHALL be persisted by the execution thread so database logging
  cannot block container termination or change another thread's tenant context.
  *Code:* `Containers::Provision`.
  *Test:* `spec/services/containers/provision_spec.rb`.
- [x] **CONTAINER-RUNTIME-079** — When an owner explicitly confirms an image
  already recorded by a failed build, reconciliation MAY recognize its completed
  artifact only after verifying successful complete native phases and commit,
  the original immutable digest, no monitoring failure, matching artifact
  ownership/base/architecture/runtime, creation before the original completion
  time and within its admitted budget, and independent container absence.
  Recovery SHALL preserve the original failed receipt, status, completion time
  and confirming actor without executing or renewing the attempt. Publication,
  registration and review selection SHALL retain their separate gates.
  *Tests:* `spec/services/review_dependency_images/reconcile_artifact_spec.rb`.

- [x] **CONTAINER-RUNTIME-080** — When a project opts into automatic prepared
  review dependencies, a new automatic PR review MAY reuse only an exact
  compatible registered image using uncached head identity and bounded immutable
  dependency inputs. The match SHALL include project/account, admitted host,
  successful cleanup, active image, base image, recipe, Ruby runtime and platform.
  Selection SHALL be idempotent and retain fresh-checkout verification. Disabled
  mode SHALL discard unused automatic selections and use ordinary review execution
  with a fallback receipt and no image lookups. Manual/non-review runs, explicit
  selections and live environments SHALL
  retain their existing behavior. Selection SHALL NOT build/register images,
  execute repository code on the host or alter pilot flags.
  *Code:* `ReviewDependencyImages::AutomaticSelection`,
  `ReviewDependencyImages::Selection`, `AgentRun`.
  *Tests:* `spec/services/review_dependency_images/automatic_selection_spec.rb`,
  `spec/services/review_dependency_images/selection_spec.rb`.

- [x] **CONTAINER-RUNTIME-081** — Automatic prepared-image selection SHALL be
  an optional fast path. Missing, incompatible, unregistered or unavailable images
  and bounded lookup failures SHALL record a sanitized fallback outcome and permit
  ordinary isolated review execution with bounded in-container dependency setup.
  Disabling the fast path SHALL avoid image/input lookups without blocking review
  execution or changing the flag. Explicit image selections and selected-image
  provisioning/checkout verification SHALL retain their trust checks.
  Historical environment stops, including limited reviews, MAY receive one ordinary
  fallback attempt per current PR head within existing review budgets. Active-run
  exclusion and queue uniqueness SHALL prevent duplicate runs. A limited fallback
  review at an unchanged head SHALL NOT cause an automatic retry loop, grant clean
  review credit or satisfy missing merge validation. Actual unposted execution
  failures SHALL retain bounded provider retries. A newly compatible unattempted
  image, a changed head, or newly usable authenticated CI validation for that
  exact head MAY permit normal recovery within existing budgets. CI recovery SHALL
  bind its durable claim to the current head and exact successful check/workflow
  attempt context, and SHALL not treat stale, incomplete, failed or unavailable
  CI as passing evidence. A changed CI context authorizes only a review attempt;
  it SHALL NOT grant clean-review credit, merge permission, an allowance, or a
  counter reset.
  Queue admission SHALL validate the CI context shape and fingerprint against the
  locked issue's project, PR identity and current scanned head before claiming it;
  stale or malformed contexts SHALL NOT create a run. Queue admission SHALL
  recheck the durable claim under its existing admission
  lock before creating a run, including when the earlier review is terminal.
  Attempt and retry identity SHALL use the recorded checkout head, then legacy
  pre-run head, then admitted head when checkout provenance is absent. A merge-base
  SHALL NOT establish the reviewed head or override later checkout provenance.
  *Code:* `ReviewDependencyImages::AutomaticSelection`,
  `Activities::ScanPaidPrsActivity`.
  *Tests:* `spec/services/review_dependency_images/automatic_selection_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **CONTAINER-RUNTIME-082** — When a local or remote Docker operation
  receives a remaining transport budget, Paid SHALL apply that budget to the
  total HTTP request and its connect, read and write limits, with transport
  retries disabled. An inherited phase limit SHALL NOT prematurely terminate
  an otherwise admitted request. Scoped options SHALL preserve connection and
  TLS settings without mutating the original connection; calls without a
  supplied budget SHALL preserve their existing transport options. Temporary
  container connections SHALL be restored after success or failure. No caller
  deadline, execution allowance or spent attempt SHALL be renewed (#6150).
  Explicit stop grace, including zero, SHALL reach the daemon's stop query
  rather than being dropped or serialized only in the request body. The
  daemon grace and remaining HTTP budget SHALL remain independent, and an
  omitted grace SHALL preserve the daemon default.
  *Tests:* `spec/services/containers/backends/local_docker_spec.rb`,
  `spec/services/containers/backends/remote_docker_spec.rb`.
  *Code:* `Containers::Backends::LocalDocker`, `Containers::Backends::RemoteDocker`.

- [x] **CONTAINER-RUNTIME-097** — The restricted firewall SHALL use a private
  writable lock location with a read-only root. Git-enabled policies SHALL
  include the observed GitHub Git ranges used by the pilot. The agent image
  SHALL make its Git credential helper readable and executable by the agent.
  *Code:* `app/services/network_policy.rb`, `docker/agent/Dockerfile`.
  *Tests:* `spec/services/network_policy_spec.rb`, `scripts/test-agent-image-inner.sh`.

- [x] **CONTAINER-RUNTIME-098** — For Codex API-key execution, Paid SHALL
  configure the OpenAI Responses proxy at its versioned URL, using only the
  run-scoped credential and the current execution's runner ID. A fallback
  SHALL be able to override the initial runner ID. Managed subscription
  authentication SHALL retain its own configuration. The generated provider
  table SHALL have a single owner that the agent-image contract checks read.
  *Code:* `app/services/containers/provision.rb`.
  *Tests:* `spec/services/containers/provision_spec.rb`,
  `spec/lib/runner_support_spec.rb`, `spec/lib/provider_support_spec.rb`,
  `scripts/test-agent-runner-contracts.sh`,
  `scripts/test-agent-provider-contracts.sh`.

- [x] **CONTAINER-RUNTIME-096** — When an upgraded Docker exec stream resets
  after an exec ID has been allocated, Paid SHALL inspect that same exec once
  on a fresh, bounded connection and report its state or an unknown outcome.
  Paid SHALL preserve any existing deadline and exclude command content and
  credentials from diagnostics. For the main agent command, Paid SHALL
  preserve eligible workspace evidence, notify the operator and prevent
  automatic activity replay whenever output remains incomplete, even if
  the exit status is zero. Rechecking preserved work SHALL keep the specific
  interruption notice until the user retries the run and SHALL resolve any
  earlier generic preserved-work notice for the same run. Other admission
  notices SHALL remain. An interrupted implementation SHALL block blind
  replacement even without retained files.
  *Tests:* `spec/services/containers/docker_exec_with_stdin_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`,
  `spec/services/agent_runs/recheck_issue_eligibility_spec.rb`.
  *Code:* `Containers::DockerExecWithStdin`, `Activities::RunAgentActivity`,
  `AgentRuns::AdmissionInbox`, `AgentRuns::DockerInterruption`, `AgentRun`.

- [x] **CONTAINER-RUNTIME-095** — For remote Docker agent commands with framed
  stdin, Paid SHALL verify the input length, launch the command once detached
  and recover output after a connection reset within the original deadline.
  The input SHALL be private to the container and unlinked before launch.
  If launch fails before a start request, Paid SHALL attempt to remove the
  staged input within the original deadline. An output limit breach SHALL
  be identified separately from a transport failure.
  It SHALL deliver the missing bytes once, use the original Docker exec's
  terminal exit code and never start a replacement command for recovery.
  Paid SHALL verify both output lengths against the completion record and
  preserve UTF-8 characters across read boundaries. A deliberate abort or
  watchdog stop SHALL retain its classification if the reader is interrupted.
  Paid SHALL log the failed read operation, attempt and underlying error
  class or reader status, including when a retry succeeds. On interruption
  Paid SHALL retain those details with the last confirmed exec state and
  identify the affected operation in the Inbox without exposing payloads.
  The output copy SHALL be bounded, private to the container and excluded
  from the checkout. Unavailable, incomplete or truncated output SHALL
  follow CONTAINER-RUNTIME-096. Local and interactive execs retain their
  original transport.
  *Tests:* `spec/services/containers/remote_agent_exec_spec.rb`,
  `spec/services/containers/provision_spec.rb`.
  *Code:* `Containers::RemoteAgentExec`, `Containers::Provision`.

- [x] **CONTAINER-RUNTIME-083** — Optional preparation SHALL reuse a verified
  compatible registered image or join one scheduler-owned preparation per
  project/host/fingerprint. Image building, admission deferral and registration
  SHALL NOT be prerequisites for reviewer execution. Independent prewarming and
  preparation SHALL retain authorization, capacity, expiry, finite attempts,
  cleanup and separate registration controls. Shared requirements and selection
  SHALL preserve fresh provisioning and checkout verification. A spent build
  attempt SHALL NOT be silently renewed.
  *Tests:* `spec/services/review_dependency_images/admission_spec.rb`,
  `spec/services/review_dependency_images/automatic_selection_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_spec.rb`.

- [x] **CONTAINER-RUNTIME-084** — When an automatic review records a versioned
  unavailable `compatible_image_unavailable` receipt, failure streaks and review
  round counts SHALL exclude it consistently in Ruby and database queries.
  Other goals, manual runs and other receipt outcomes SHALL retain their
  existing accounting. Exclusion SHALL NOT reset history or grant review credit.
  *Tests:* `spec/services/reviews/environment_blocked_runs_spec.rb`,
  `spec/services/pull_requests/progress_state_spec.rb`,
  `spec/temporal/activities/scan_paid_prs_activity_retry_limit_spec.rb`.

- [x] **CONTAINER-RUNTIME-085** — When fallback publication stages a changed
  `Gemfile.lock` or `gems.locked`, Paid SHALL validate its checksum metadata with
  Bundler in the existing owning container before committing. Option-like paths
  SHALL remain literal validator arguments. Invalid metadata,
  empty RubyGems checksums on any recorded platform, or unavailable validation
  SHALL refuse the commit while preserving staged work. Failure SHALL identify
  affected staged paths and a Bundler repair/retry route in bounded diagnostics,
  without including file contents or raw command output. Paid-owned verification
  SHALL NOT publish lockfile mutations it introduces, including otherwise valid
  metadata changes; intended agent edits present before verification SHALL remain.
  Lockfile failures SHALL use existing post-run failure retention and SHALL NOT
  mark the responsible run successful. Inspection SHALL preserve bounded
  reconnect retries and cancellation outcomes; a reconnect failure reported
  through inspection SHALL retain the existing operational-failure
  classification for PR escalation.
  Validation SHALL support installed Bundler 2 and 4 APIs and resolve PATH
  sources against the lockfile's adjacent Gemfile or gems.rb. Invalid metadata
  and unavailable parser/environment context SHALL have distinct diagnostics.
  Staged and inspected Git path boundaries SHALL survive normal execution
  sanitation without merging filenames or losing embedded whitespace. Invalid
  or unavailable path transport SHALL refuse publication, not truncate evidence.
  Verification inspection SHALL run only when resolved before-commit checks
  execute; empty, performance-only and after-commit-only configurations SHALL
  retain their no-container evaluation path.
  Valid intentional
  upgrades, legacy checksum-free locks and non-RubyGems sources SHALL retain
  their native semantics. Validation SHALL NOT rewrite pins, fetch dependencies,
  create another container, renew authority or replace normal CI/review gates.
  *Tests:* `spec/models/agent_run_spec.rb`,
  `spec/services/containers/git_operations_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`.
  *Code:* `Containers::GitOperations#validate_staged_files!`,
  `Activities::RunAgentActivity#evaluate_pre_commit_requirements`.

- [x] **CONTAINER-RUNTIME-087** — During a fallback commit with one verified
  incoming merge parent, the existing per-focus file limit SHALL exclude staged
  nondeleted paths whose indexed content and mode equal that parent. The parent
  SHALL match the source PR's current named base or, for a run without a source
  PR, the current default branch; a prior parent requires provider-confirmed
  ancestry to that tip. Local tracking refs SHALL NOT supply that authority.
  Missing, changed, ambiguous, malformed or unavailable evidence SHALL retain the ordinary
  count. Agent edits and conflict resolutions differing from the parent SHALL
  count; the staged path list SHALL refresh after provider I/O, and all staged
  paths SHALL retain artifact and lockfile validation. Rejection
  SHALL preserve merge metadata and staged work without changing limits, attempts
  or publication authority.
  *Tests:* `spec/services/containers/git_operations_merge_commit_spec.rb`,
  `spec/services/containers/git_operations_spec.rb`.
  *Code:* `Containers::GitOperations#validate_staged_files!`.

- [x] **CONTAINER-RUNTIME-092** — When a started `create_pr` execution fails or
  times out, cleanup SHALL reserve its named workspace on the recorded owning
  backend before destructive preparation or terminal-run cleanup. Container
  teardown SHALL still stop execution. The reservation SHALL retain the original
  failure, identify its execution and workspace, remain pending inspection, and
  use the existing bounded diagnostic retention and disk-pressure policy.
  Repeated cleanup SHALL NOT extend or renew an expired execution reservation.
  A later authorized execution SHALL bind a separate reservation to its own
  start and container. Pre-agent
  failures, successful runs, cancellations and stale container owners SHALL NOT
  create this reservation. Normal cleanup and no-container fallback SHALL honor
  it until expiry, after which ordinary cleanup SHALL reclaim the workspace.
  While reserved, the workspace SHALL block blind replacement and destructive
  provider-fallback re-cloning; pre-agent fallback SHALL remain available.
  Janitors SHALL reserve discovered existing workspaces before first deletion,
  including volume-only ownership. Recorded terminal failures SHALL anchor that
  period to completion, not discovery. Pool deletion SHALL recheck ownership
  under the run lock. Full diagnostic retention SHALL preserve its container
  protection and pending-work guard after a confirmed stop; a failed or superseded
  stop SHALL NOT report that promotion successful.
  Retained or superseded cleanup SHALL NOT clear the owner's handles, schedule
  its resource for deletion or report successful removal. Automatic cleanup
  SHALL defer for a current running/claimed owner or full diagnostic retention.
  Retention SHALL NOT grant execution, publication, acceptance or retry authority.
  *Tests:* `spec/services/containers/retain_failed_workspace_spec.rb`,
  `spec/services/containers/retain_failed_workspace_cleanup_review_spec.rb`,
  `spec/services/containers/provision_failed_workspace_spec.rb`,
  `spec/services/containers/pool_manager_workspace_retention_spec.rb`,
  `spec/jobs/agent_run_resource_janitor_job_spec.rb`,
  `spec/jobs/docker_orphan_cleanup_job_spec.rb`,
  `spec/mcp/tools/get_agent_run_spec.rb`,
  `spec/views/agent_runs/workspace_retention_partial_spec.rb`,
  `spec/temporal/activities/run_agent_activity_workspace_retention_spec.rb`.
  *Code:* `Containers::RetainFailedWorkspace`, `Containers::Provision`, `AgentRun`,
  `Containers::PoolManager`, `AgentRunResourceJanitorJob`, `DockerOrphanCleanupJob`,
  `Tools::GetAgentRun`, `Activities::RunAgentActivity`, `Activities::CleanupContainerActivity`,
  `app/views/agent_runs/_workspace_retention.html.erb`.

- [x] **CONTAINER-RUNTIME-090** — Queue dispatch SHALL evaluate and cache capacity
  policy per candidate backend. Exhausted memory and sampling-budget failures
  SHALL deny only that backend, including during manual fallback, while eligible
  work on another host remains dispatchable in the same bounded pass.
  Automatic-mode downgrades and unavailable-policy manual fallback SHALL apply
  per backend, and an automatic owner's downgraded backend SHALL retain its
  sampled memory ceiling. Manual-only passes SHALL retain lazy policy sampling; a cached
  host-safety denial SHALL remain effective for later owners on that host.
  Existing placement constraints and global policy limits SHALL remain enforced.
  *Tests:* `spec/jobs/process_run_queue_job_spec.rb`.
  *Code:* `ProcessRunQueueJob#build_host_admission_evaluations`.

- [x] **CONTAINER-RUNTIME-094** — Before a safety-net auto-commit, Paid SHALL
  reject changed nondeleted index blobs larger than 104857600 bytes using
  bounded metadata-only inspection, without executing filters or hooks for
  inspection. Boundary-size blobs, ordinary source, deletions and small staged
  large-file-storage pointers SHALL remain eligible under existing guards.
  Missing, malformed or over-budget metadata SHALL fail closed. Rejection
  SHALL preserve staged source and artifact evidence and report at most three
  object IDs/sizes without contents or new retry authority.
  *Tests:* `spec/services/containers/git_operations_blob_size_spec.rb`.
  *Code:* `Containers::GitOperations#commit_uncommitted_changes`.
