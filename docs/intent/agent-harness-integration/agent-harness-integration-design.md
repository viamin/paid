---
parent: PAID
prefix: AGENT-HARNESS
---

# Low-Level Design: AgentHarness Integration

> Companion to [`docs/high-level-design.md`](../../high-level-design.md) and
> [RDR-007](../../rdrs/RDR-007-agent-cli-abstraction.md). This LLD documents
> the shipped boundary between Paid and `agent_harness`.

## Purpose

Paid delegates application-level agent and LLM execution to `agent_harness`
instead of maintaining provider-specific command builders, API clients, or
execution result parsers in the control plane. The integration boundary must
stay narrow enough that provider churn is absorbed in `agent_harness`, while
Paid still controls container isolation, run state, and audit persistence.

## Runtime Contract

### Execution planning

`Runners::HarnessExecutionPlan` is the app-level adapter from Paid runner
records and runner keys to `agent_harness` providers. It:

- resolves the harness provider class from the runner key,
- builds the provider config through `AgentHarness.build_config`,
- forces `externally_sandboxed = true` because execution already happens in the
  agent container,
- and returns the harness plan payload (`command`, `env`, `preparation`) as the
  contract Paid uses for container execution.

This contract is used both for persisted `Runner` records and for app-level
runner keys that do not require a per-user `Runner` row.

### Direct-outbound credential isolation

Provisioning seeds baseline container env with Paid secrets-proxy credentials
(per-run proxy tokens and proxy base URLs for each provider family). A
direct-outbound runtime — e.g. OpenCode configured with a user provider API
key — talks to the upstream provider directly, so those proxy credentials are
unused and must not ride along in the runner process environment.
`Runner#opencode_direct_outbound_unset_env` lists the proxy-credential
variables to unset, minus whatever the runtime itself sets for the selected
provider (the real upstream key and base URL), so the runner process carries
only provider credentials that are actually its own.

### Container execution

`Containers::HarnessExecutor` is the execution-side adapter. It takes the
planned harness command and runs it through `AgentRun#execute_in_container`,
preserving the command, environment, and any `AgentHarness::ExecutionPreparation`
file writes while translating the container result back into
`AgentHarness::CommandExecutor::Result`.

Paid owns the container boundary; `agent_harness` owns provider-specific command
shape and response normalization.

### LLM selection calls

When Paid needs an application-level LLM decision outside the main coding run,
it still routes through `agent_harness`. `Models::MetaAgentSelector` is the
representative path here: it calls `AgentHarness.send_message` for model
selection instead of issuing raw provider HTTP calls.

## Accepted Divergence

RDR-007's older "out of scope" note about API-only planning/evaluation paths is
stale. Current Paid guidance routes application-level LLM calls through
`agent_harness`, with the secrets proxy remaining the infrastructure exception
for container-authenticated traffic.

## References

- `app/services/runners/harness_execution_plan.rb`
- `app/services/containers/harness_executor.rb`
- `app/services/models/meta_agent_selector.rb`

## Protocol-specific runtime bases

MiniMax OpenCode uses an Anthropic SDK base ending in `/anthropic/v1`.
The harness Messages transport appends `v1/messages`, so its `chat_base_url`
uses the `/anthropic` API root. The provider catalog declares both bases;
Paid passes configuration while agent-harness owns requests and classification.
A public preflight HTTP fixture verifies the composed path and unchanged CLI
base without calling a live provider.

## Explicit stdin transport

Paid preserves optional `stdin_data` from the public harness plan, including
when review flags or authentication wrappers transform the command. The last
command argument remains provider-owned; it must not be replaced with the
original prompt. Smoke execution uses the same transport as coding execution.

Docker's upgraded attachment remains open while output streams. Coding execs
therefore read the declared byte length in a bounded Python launcher, then
send those exact bytes through a child pipe that closes at EOF. Prompt content
never becomes an argument or environment entry. The existing container
watchdog, output handling, preparation cleanup and authentication boundaries
still apply. Standalone text execution retains its existing framed launcher.

GLM preflight results distinguish performed checks from skipped unsupported
runtimes. Paid records only allowlisted stage/status/operation diagnostics;
a skipped check does not establish successful provider connectivity.

## GLM provider diagnostics

OpenCode runtimes for z.ai pass their provider identity, catalog API endpoint
and configured model through the public harness runtime. The diagnostic
credential is pinned to the selected runtime key; unrelated ambient GLM keys
cannot override it. The coding-plan
provider uses `zai-coding-plan`; the standard API uses `zai`. The harness owns
model-prefix normalization, requests and error classification. These diagnostic
fields do not replace the CLI's built-in provider configuration or add proxy
credentials. MiniMax retains its distinct Messages endpoint.

Enabling API probes also preserves application cooldown behavior: normalized
public rate-limit codes enter Paid's existing rate-limit path with their
retry-after and subscription evidence, rather than becoming CLI failures.

## Optional startup optimizations

RTK remains enabled only for supported runner integrations. Paid does not install
its OpenCode local plugin: OpenCode waits for config-directory dependency installs
when local plugins exist, blocking cold container startup before provider execution.
Re-enabling this optimization requires bounded cold-start acceptance with the pinned
OpenCode version. CodeGraph setup and provider-owned planning remain independent.

## Optional token optimizations

RTK and CodeGraph setup must not stop the agent container. Their process deadlines
expire before the container execution watchdog; a failed or timed-out setup logs a
warning and leaves coding available. The container watchdog remains the outer
bound for an unresponsive transport.
