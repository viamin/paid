# EARS Specs: AgentHarness Integration

- [x] **AGENT-HARNESS-009** — When Paid requests unattended OpenCode execution
  inside its external container sandbox, the execution plan SHALL preserve the
  public harness permission environment; text-only requests SHALL continue to
  deny tools even when unattended execution is requested.
  *Tests:* `spec/services/runners/harness_execution_plan_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`.

> Testable claims for Paid's `agent_harness` integration boundary.
> Status markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.

- [x] **AGENT-HARNESS-001** — When Paid builds an execution plan for a runner
  or runner key, the system SHALL delegate provider planning to
  `agent_harness` and mark the provider config as externally sandboxed because
  the agent container is the sandbox boundary.
  *Code:* `Runners::HarnessExecutionPlan`.

- [x] **AGENT-HARNESS-002** — When Paid executes a planned harness command, the
  system SHALL run it through `AgentRun#execute_in_execution_environment` and translate the
  result back into `AgentHarness::CommandExecutor::Result`, preserving command,
  env, preparation, and optional stdin data.
  *Code:* `Containers::HarnessExecutor`.

- [x] **AGENT-HARNESS-003** — When Paid performs an application-level LLM model
  selection, the system SHALL call `AgentHarness.send_message` rather than a
  raw provider API client.
  *Code:* `Models::MetaAgentSelector`.

- [x] **AGENT-HARNESS-004** — When a direct-outbound runner runtime (e.g.
  OpenCode with a user provider API key) is planned for container execution,
  the system SHALL strip the Paid secrets-proxy credentials seeded as baseline
  container env from that runtime's process environment, keeping only the
  variables the runtime itself sets for the selected upstream provider.
  *Tests:* `spec/models/runner_spec.rb`,
  `spec/services/runners/harness_execution_plan_spec.rb`.
  *Code:* `Runner#opencode_direct_outbound_unset_env`.

- [x] **AGENT-HARNESS-005** — When Paid provides a MiniMax OpenCode runtime,
  its harness Messages preflight base SHALL be the Anthropic API root so the
  transport composes `/anthropic/v1/messages` exactly once. The OpenCode SDK
  environment SHALL retain its `/anthropic/v1` base. Authentication, model,
  proxy isolation and provider-owned response classification SHALL remain
  unchanged.
  *Code:* `Runner#opencode_runner_runtime`, `RunnerProviderCatalog`.
  *Test:* `spec/models/runner_spec.rb`.

- [x] **AGENT-HARNESS-006** — When a public harness execution plan supplies
  `stdin_data`, Paid SHALL preserve its exact bytes through coding, smoke,
  legacy executor and standalone text execution without reconstructing it in
  argv or environment. EOF-driven children SHALL receive EOF after the input,
  even when the Docker attachment stays open. Plans without stdin SHALL
  retain their existing behavior. Provider planning, authentication isolation,
  preparation, streaming and deadline policies SHALL remain authoritative.
  *Code:* `Runners::HarnessExecutionPlan`, `Containers::HarnessExecutor`,
  `Containers::Provision`, `Activities::RunAgentActivity`.
  *Tests:* `spec/services/runners/harness_execution_plan_spec.rb`,
  `spec/services/containers/harness_executor_spec.rb`,
  `spec/services/containers/provision_spec.rb`,
  `spec/temporal/activities/run_agent_activity_spec.rb`.

- [x] **AGENT-HARNESS-007** — When Paid builds a z.ai or z.ai coding-plan
  OpenCode runtime, it SHALL supply the matching public harness provider
  identity, catalog chat endpoint, configured model and selected credential so
  the existing harness preflight performs the API check. Ambient credentials
  SHALL NOT replace that selected credential. The harness SHALL retain model-prefix
  normalization and provider error classification. Paid SHALL preserve the
  CLI's built-in provider configuration, credential isolation and MiniMax
  Messages behavior, and SHALL NOT introduce provider HTTP calls or persist
  secrets in diagnostics.
  *Code:* `Runner#opencode_runner_runtime`.
  *Test:* `spec/models/runner_spec.rb`.

- [x] **AGENT-HARNESS-008** — When Paid initializes optional token optimizations
  for an OpenCode runner, it SHALL skip RTK plugin installation so cold plugin
  dependencies cannot block agent startup. RTK initialization for other supported
  runners and CodeGraph setup SHALL remain optional. When any optional setup
  command exceeds its budget, Paid SHALL stop that command without stopping the
  agent container, log the failure, and continue without the optimization.
  *Code:* `Containers::TokenOptimization`.
  *Test:* `spec/services/containers/token_optimization_spec.rb`.
