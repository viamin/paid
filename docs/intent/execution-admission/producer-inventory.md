# Provisioning inventory for central admission

## Evidence and limits

Source audit: accepted main `4fb1888252d19a299bc89ab8085c8ba019a304bd`,
2026-12-06. This is a static call-site inventory, not proof that any path has a
universal fenced reservation, successful runtime acceptance or complete cleanup.
No containers, jobs or operating flags were changed for this audit.

Searches cover backend `create_container` / `start_container`, direct
`Docker::Container.create`, runner/provisioner entry points and tracked
`docker run` / `docker build` scripts in `app`, `lib`, `bin` and `scripts`.
New producers and provider subprocess/API paths require continued conformance
coverage; textual searches alone do not prove a negative.

## Current paths and required ownership

| Family | Current source | Observed admission boundary / required design treatment |
| --- | --- | --- |
| Agent and native validation execution | `app/jobs/process_run_queue_job.rb`; `app/services/technical_prerequisites/execution_admission.rb`; `app/services/execution_runners/local_docker_runner.rb`; `app/models/agent_run.rb` | Shared AgentRun admission is present; bridge its reservation and dispatch fencing. Child aggregate and universal permit enforcement still need proof. |
| Review dependency images | `app/services/review_dependency_images/prepare.rb`; `app/services/review_dependency_images/build.rb`; `app/jobs/build_review_dependency_image_job.rb` | Independent prepare-time capacity/lock check before persistence; low-priority execution delivery. Persist pending demand and integrate shared admission without resetting attempts. |
| Interactive chat workspaces | `app/jobs/chat_sessions/provision_container_job.rb`; `app/services/chat_sessions/provision_workspace.rb`; `app/services/containers/provision_for_chat.rb` | Workspace job uses low_priority and per-account deduplication; provisioner directly creates/starts its container with 2 GiB/one CPU defaults. No scheduler-owned protected chat reservation is established by these limits. |
| Chat/API text inference | `app/jobs/chat_sessions/process_message_job.rb`; `app/services/containers/standalone_text_executor.rb` | Message job uses default; isolated text executor directly provisions. Add the interactive profile and bounded worker/capacity lane; preserve inference authority/isolation. |
| Knowledge analysis and embeddings | `app/services/knowledge/analysis_runner.rb`; `app/services/knowledge/containerized_runner.rb`; `app/services/knowledge/embedding_runner.rb` | Direct backend creation with local lifetime/cleanup handling. Require a registered owner/profile and classify interactive demand versus batch work explicitly. |
| Previews and screenshot browser | `app/services/previews/provision.rb`; `app/services/screenshots/container_capture.rb` | Preview uses Provision; capture additionally creates Chrome. Bind both to the session/attempt's admitted peak rather than assuming an earlier agent reservation covers extra containers. |
| Browser verification and MCP | `app/services/agent_runs/verification.rb`; `app/services/containers/mcp_provisioner.rb` | Browser/MCP resources may be children of a run. Verify their aggregate envelope and fenced parent/extension before creation or restart. |
| Shared service containers | `app/services/containers/service_provisioner.rb` | Service lifecycle creates/restarts resources used across operations. Give each shared service one centrally owned allocation; reference it rather than charging/releasing it once per consumer. |
| Warm container pool | `app/services/containers/pool_manager.rb`; `app/services/containers/provision.rb` | Replenishment provisions independently of a future run. Admission must cover idle inventory; claim/reuse transfers the existing allocation atomically. |
| Credential/login helpers | `app/jobs/claude_credential_keep_warm_job.rb`; `app/services/claude_login_sessions/interactive_login.rb` | Maintenance Provision and direct login container paths. Use bounded maintenance/interactive profiles; capacity never grants new credential authority. |
| Host setup and SDK metadata probe | `app/services/docker_hosts/setup_action_runner.rb`; `app/services/sdk_build_environments/metadata_probe.rb` | Disposable create/start paths. Require a typed finite operation or bootstrap envelope, including failure cleanup. Probe deadlines/isolation alone do not reserve capacity. |
| Operator build and acceptance scripts | `scripts/build-agent-image.sh`; `scripts/test-agent-image.sh`; `scripts/test-agent-provider-contracts.sh`; `scripts/test-agent-runner-contracts.sh`; `scripts/test-paid-journey-launch-contract.sh` | Direct Docker CLI operations. Paid-invoked runs need a scheduler-backed CLI request/permit; user-run unrelated work remains observed overhead, without a claim of scheduler control. |
| Daemon-side image operations | `scripts/build-agent-image.sh`; backend image pull/commit calls; publication helpers | Attribute build, pull, commit and push work to a reservation even when it does not create a long-lived guest. A container memory limit does not cover Docker-daemon work. |
| Docker backend boundary | `app/services/containers/backends/local_docker.rb`; `app/services/containers/backends/remote_docker.rb`; `app/services/containers/backends/swarm.rb` | Local/remote call Docker::Container.create; Swarm maps its API separately. Enforce admitted create/start permits at the actual backend/provider boundary, including direct callers. |
| Bootstrap/control-plane and external providers | `bin/setup`; Docker Compose services; runner/provider adapters | Declare the system envelope and registered job classes. Inventory non-Docker/remote provider operations before strict activation; local Docker metrics are not their capacity proof. |

## Coverage record required before strict activation

For each family, delivery must name the typed owner and profile, admission
entry point, child/physical ownership mapping, create/start enforcement, expiry
and cleanup/reconciliation paths, source tests, actual adoption and operating
receipt. Mark uncovered or unsupported paths explicitly. Do not replace this
inventory with an image-only success claim.

Readiness must also classify every GoodJob/Temporal execution category as a
bounded control-plane operation or an admitted workload. A queue declaration
is transport evidence, not a capacity reservation. Metadata-only jobs must
not use their classification to start heavyweight children.

## First image adapter delivery

The default-off `central_execution_admission` adapter uses
`ExecutionReservation` with `ReviewDependencyBuild` as the typed owner.
`Prepare` persists finite pending demand; `ProcessRunQueueJob` selects it with
AgentRun heads, and `AdmitImage` grants the reviewed profile under the shared
admission lock. `BuildReviewDependencyImageJob` requires the persisted delivery
identity; local Docker create/start verifies the current permit and owned
container identity. Existing AgentRun admission remains its execution authority.

`GetReviewDependencyImages` exposes owner, source, host, resources and deadlines;
`ManageReviewDependencyImage` provides confirmed prepare, cancel and reconcile.
Cancellation and `ReconcileImageExecutionsJob` retain uncertain resources;
maintenance reconciliation is limited to two owners per pass, three attempts
with cooldown and a sixty-second job ceiling. It cannot start replacement work.

Source queue declarations are `low_priority` for image execution and
`maintenance` for bounded cleanup. Actual served slots, worker source adoption,
control-plane headroom and a queued-to-cleaned image receipt remain operating
acceptance requirements. These declarations and source tests do not establish
reserved control-plane capacity or universal provisioning enforcement.

Other inventory families above remain unmigrated or unverified. Strict central
activation remains unavailable until every family has its required adapter or
explicit unavailable result. The first image delivery does not close #5520.
