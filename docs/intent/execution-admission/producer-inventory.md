# Provisioning inventory for central admission

## Reconciliation scope

This is the current source reconciliation for #6274 at
`35e5ff67bc793f8a7da8414164b3a161fc777cbe`, conducted on 2026-12-10.
It reconciles Final [RDR-084](../../rdrs/RDR-084-central-execution-admission.md),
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

| Family | Source paths | Qualified owner | Implementation | Source verification | Operating verification | Strict availability and remaining outcome |
| --- | --- | --- | --- | --- | --- | --- |
| AgentRun, native execution and children | `process_run_queue_job.rb`; `technical_prerequisites/execution_admission.rb` | #6274 | unknown | source-tested | not run | unavailable — bind the existing AgentRun dispatch to a reservation, fence children and prove peak accounting. |
| Review dependency images | `execution_admission/admit_image.rb`; `execution_admission/image_permit.rb` | closed #6152; review lifecycle remains #6155 | implemented | source-tested | not run | registered only — retain its delivered history; it does not prove another family or review waiting. |
| Chat workspaces and text | `chat_sessions/provision_workspace.rb`; `standalone_text_executor.rb` | #6274 | unknown | not run | not run | unavailable — add interactive headroom and served-slot adapter without granting inference authority. |
| Knowledge and embeddings | `knowledge/analysis_runner.rb`; `knowledge/embedding_runner.rb` | #6274 | unknown | not run | not run | unavailable — typed batch/interactive owners, profiles and cleanup proof are missing. |
| Previews, browser verification and MCP | `previews/provision.rb`; `containers/mcp_provisioner.rb` | #6274 | unknown | not run | not run | unavailable — account for child peaks and fence create/restart under a parent or extension. |
| Shared services | `containers/service_provisioner.rb` | #6274 | unknown | not run | not run | unavailable — one persistent owner and atomic consumer references are missing. |
| Warm pools | `containers/pool_manager.rb` | #6274 | unknown | not run | not run | unavailable — idle inventory reservation and atomic handoff are missing. |
| Credential and login helpers | `claude_login_sessions/interactive_login.rb`; `claude_credential_keep_warm_job.rb` | #6274 | unknown | not run | not run | unavailable — finite maintenance/interactive profiles must preserve independent credential authority. |
| Host setup and SDK probes | `docker_hosts/setup_action_runner.rb`; `sdk_build_environments/metadata_probe.rb` | #6274 | unknown | not run | not run | unavailable — a typed finite operation or bootstrap envelope and cleanup proof are missing. |
| Paid CLI, build, publication and daemon work | `scripts/build-agent-image.sh`; `scripts/test-agent-image.sh` | #6274 | unknown | not run | not run | unavailable — Paid-invoked CLI and daemon cost need a scheduler-backed request; unrelated user Docker remains observed overhead. |
| Backend create/start boundaries | local, remote and Swarm backend adapters | #6274 | unknown | not run | not run | unavailable — the image fence is local/image-specific; all registered backend and provider boundaries remain required. |
| Bootstrap, control plane and external providers | `bin/setup`; `reconcile_image_executions_job.rb` | #6274; pending acceptance/maintenance remains #5520 | unknown | not run | not run | unavailable — classify every GoodJob/Temporal category, establish the bounded system envelope and retain provider/resource ownership. |

`ExecutionAdmission::ProducerInventory` is the source-drift and strict-activation
preflight for this table. Its source test fails if a registered path disappears
or if all families are represented as activation-ready before their operating
receipts exist.

## Conformance and verification plan

| Acceptance area | Smallest credible evidence | Current result |
| --- | --- | --- |
| Inventory, exact owners and strict activation | `ExecutionAdmission::ProducerInventory` service test, this revision | source-tested; strict activation unavailable |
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
