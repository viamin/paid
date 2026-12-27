# Provisioning inventory for central admission

## Reconciliation scope

This is the current source reconciliation for #6274 at
`35e5ff67bc793f8a7da8414164b3a161fc777cbe`, conducted on 2026-12-10 and
re-checked on 2026-12-11 for producer path coverage. It reconciles Final
[RDR-084](../../rdrs/RDR-084-central-execution-admission.md),
the [HLD](../../high-level-design.md), the execution-admission
[LLD](execution-admission-design.md), its [EARS claims](execution-admission-specs.md),
and the producer paths below. It is not an operating acceptance receipt.

The inventory separates implementation, source verification and operating
verification. `unavailable` means strict universal activation must reject that
family; it does not alter an existing producer's feature, credential or
execution authority. `unknown` is not a passing or unsupported result.

| Status | Meaning |
| --- | --- |
| implemented | Registered adapter and fenced boundary exist in source. |
| source-tested | Focused source evidence exists, but it does not establish deployment or bounded operating behavior. |
| operating-verified | A bounded devcontainer receipt exercises the adapter through scheduler and backend interfaces. |
| unknown | The source path is known but its adapter, resource ownership or verification is absent. |
| unavailable | Strict activation must not claim this family is centrally admitted. |

## Qualified ownership and evidence

Paths are relative to the repository root. `containers/provision.rb` is
registered by both the preview family and the warm-pool family because it
provisions for each of them.

| Family | Registered source paths | Qualified owner | Implementation | Source verification | Operating verification | Strict availability and remaining outcome |
| --- | --- | --- | --- | --- | --- | --- |
| AgentRun, native execution and children | `app/jobs/process_run_queue_job.rb`; `app/models/agent_run.rb`; `app/services/execution_runners/local_docker_runner.rb`; `app/services/technical_prerequisites/execution_admission.rb` | #6274 | unknown | source-tested | not run | unavailable — bind the existing AgentRun dispatch to a reservation, fence children and prove peak accounting. |
| Review dependency images | `app/jobs/build_review_dependency_image_job.rb`; `app/services/execution_admission/admit_image.rb`; `app/services/execution_admission/image_permit.rb`; `app/services/review_dependency_images/build.rb`; `app/services/review_dependency_images/prepare.rb` | closed #6152; review lifecycle remains #6155 | implemented | source-tested | not run | registered only — retain its delivered history; it does not prove another family or review waiting. |
| Chat workspaces and text | `app/jobs/chat_sessions/process_message_job.rb`; `app/jobs/chat_sessions/provision_container_job.rb`; `app/services/chat_sessions/provision_workspace.rb`; `app/services/containers/provision_for_chat.rb`; `app/services/containers/standalone_text_executor.rb` | #6274 | unknown | not run | not run | unavailable — add interactive headroom and served-slot adapter without granting inference authority. |
| Knowledge and embeddings | `app/services/knowledge/analysis_runner.rb`; `app/services/knowledge/containerized_runner.rb`; `app/services/knowledge/embedding_runner.rb` | #6274 | unknown | not run | not run | unavailable — typed batch/interactive owners, profiles and cleanup proof are missing. |
| Previews, browser verification and MCP | `app/services/agent_runs/verification.rb`; `app/services/containers/mcp_provisioner.rb`; `app/services/containers/provision.rb`; `app/services/previews/provision.rb`; `app/services/screenshots/container_capture.rb` | #6274 | unknown | not run | not run | unavailable — account for child peaks and fence create/restart under a parent or extension. |
| Shared services | `app/services/containers/service_provisioner.rb` | #6274 | unknown | not run | not run | unavailable — one persistent owner and atomic consumer references are missing. |
| Warm pools | `app/services/containers/pool_manager.rb`; `app/services/containers/provision.rb` | #6274 | unknown | not run | not run | unavailable — idle inventory reservation and atomic handoff are missing. |
| Credential and login helpers | `app/jobs/claude_credential_keep_warm_job.rb`; `app/services/claude_login_sessions/interactive_login.rb` | #6274 | unknown | not run | not run | unavailable — finite maintenance/interactive profiles must preserve independent credential authority. |
| Host setup and SDK probes | `app/services/docker_hosts/setup_action_runner.rb`; `app/services/sdk_build_environments/metadata_probe.rb` | #6274 | unknown | not run | not run | unavailable — a typed finite operation or bootstrap envelope and cleanup proof are missing. |
| Paid CLI, build, publication and daemon work | `scripts/build-agent-image.sh`; `scripts/test-agent-image.sh`; `scripts/test-agent-provider-contracts.sh`; `scripts/test-agent-runner-contracts.sh`; `scripts/test-paid-journey-launch-contract.sh` | #6274 | unknown | not run | not run | unavailable — Paid-invoked CLI and daemon cost need a scheduler-backed request; unrelated user Docker remains observed overhead. |
| Backend create/start boundaries | `app/services/containers/backends/base.rb`; `app/services/containers/backends/local_docker.rb`; `app/services/containers/backends/remote_docker.rb`; `app/services/containers/backends/swarm.rb` | #6274 | unknown | not run | not run | unavailable — the image fence is local/image-specific; all registered backend and provider boundaries remain required. |
| Bootstrap, control plane and external providers | `app/jobs/reconcile_image_executions_job.rb`; `bin/setup` | #6274; pending acceptance/maintenance remains #5520 | unknown | not run | not run | unavailable — classify every GoodJob/Temporal category, establish the bounded system envelope and retain provider/resource ownership. |

`ExecutionAdmission::ProducerConformance` is the source-drift and
strict-activation preflight for this table.
`bin/rails execution_admission:producer_conformance` prints its receipt: every
family with its owner and verification state, the registered paths that
vanished, the container-creating paths that no family registers, and whether
strict activation is available. CI runs the same task before the shard matrix
and `bin/ci` runs it locally, so a drifted path or an unregistered producer
fails the build instead of waiting for a reviewer to notice. The scan reads
`app`, `lib`, `bin` and `scripts`; a textual search cannot prove a negative,
so a producer that creates containers through an unregistered API still needs a
new family row.

## Conformance and verification plan

| Acceptance area | Smallest credible evidence | Current result |
| --- | --- | --- |
| Inventory, exact owners and strict activation | `ExecutionAdmission::ProducerConformance` receipt from `bin/rails execution_admission:producer_conformance`, plus its service spec, this revision | source-tested; strict activation unavailable |
| Image adapter lifecycle | Existing image admission, backend permit, cancellation and reconciliation specs owned by #6152 | source-tested only; retain #6152 history |
| Fairness, concurrent admission, child peak, stale/revoked permits, cancellation, expiry and uncertain cleanup | Focused adapter and backend tests per migrated family | not run for remaining inventory |
| Control/interactive usability under background saturation | Permanent scheduler/system test with declared served slots | not run |
| Supported workflow replay and bounded devcontainer demonstration | Exact revision, adapter and environment receipt through existing scheduler/backend interfaces | not run |

No source test, including the image suite, is operating verification. Prior
failures remain evidence; this reconciliation does not waive them. The only
authorized operating environment is the devcontainer. No production deployment,
worker restart/adoption, host credential access, capacity increase, allowance
reset, flag/default change or acceptance waiver is claimed.

## Strict activation boundary

Strict universal activation remains unavailable while any row is unavailable,
unknown, source-drifted or lacks operating verification. Every listed family
and every GoodJob/Temporal category needs a verified registered adapter or an
honest unavailable classification before activation can be considered. #5520
continues to own pending acceptance and maintenance delivery; #6155 continues
to own review-image waiting; neither is completed by this reconciliation.
