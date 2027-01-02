---
parent: PAID
prefix: RUNNER-FALLBACK
---

# Low-Level Design: Tier-Based Runner Fallback

> Companion to [`docs/high-level-design.md`](../../high-level-design.md) and
> [RDR-034](../../rdrs/RDR-034-tier-based-runner-fallback.md). This LLD
> documents the shipped tier-first runner fallback contract.

## Purpose

Runner fallback must survive primary-runner failures even when alternate
runners execute different concrete models. The implemented contract binds the
run to a tier and resolves the concrete model per runner attempt.

## Run-Level Contract

When managed Claude renewal fails during initial provisioning, an eligible
configured fallback can still use the container. Paid records the absence
of a Claude login for that run and container. Dispatch checks this record
before starting a Claude subscription attempt, including the `claude_code`
alias. This decision survives reconnects and is independent of files the
agent can write. Dispatch applies the normal runner order and tier checks.
Eligibility excludes the failed Claude subscription login rather than the
selected runner, so a healthy non-Claude selection keeps the container
available. A pinned run or a run without an eligible fallback fails
provisioning. An existing credential binding still requires its original
generation.

The container requests the Claude subscription login when the admitted
candidate chain can attempt a Claude subscription runner. A Claude API-key
selection therefore keeps a configured subscription fallback eligible, and
that API-key attempt keeps its own credential isolation by dropping the
subscription token the container may also carry.

An explicitly selected runner can be pinned for a controlled run using
`external_metadata.runner_selection_mode = "selected_only"`. This requires a
saved runner and disables queue rerouting, execution fallback, and rate-limit
fallback for that run, including associated text assessments. Explicit text
runner overrides must match the saved runner; a missing selected runner fails
before credential materialization. Provisioning evaluates only that runner and excludes
unrelated subscription credentials. Runs without this marker retain existing
fallback behavior. Remote subscription eligibility still applies.

`ModelSelection#tier` is the durable run-level routing contract. A concrete
`llm_model_id` may still be present for the first attempt or for analytics, but
fallback eligibility is driven by tier support rather than by matching a single
concrete model across every runner.

An explicit per-run model request is narrower: it is a durable user pin rather
than a tier preference. Every runner attempt resolves that exact catalog model
again under current compatibility and policy. A replacement runner that cannot
run it fails before provider work rather than silently selecting a same-tier
model. Retry successors and experiments start automatic unless their new
creation request explicitly supplies a model.

## Fallback Routing

Managed credential lease contention records a `credential_busy` attempt and
continues through the existing eligible fallback order, including selected-only
restrictions. It does not invalidate credentials, trip runner circuits, or mark
provider quota as exhausted. If the last candidate is busy, the existing run
waits 30 seconds through the established recoverable unavailable-run path.
Execution timeouts keep their existing precedence. A later substantive runner
failure keeps its normal failure outcome. No workflow commands or retry limits
change; recovery still rechecks normal admission. Cancellation or a guardrail
pause observed after contention stops fallback before another runner executes.

`Activities::RunAgentActivity` filters candidate runners by tier support,
resolves the concrete model for each attempt via `Runners::ResolveTierModel`,
and records the resolved attempt metadata on `agent_run.runners_attempted`.

The tier-capability predicate itself lives in the stateless
`Runners::TierCapability` query so dispatch and the pre-dispatch gates
evaluate one contract (#4093):

- **Dispatch** (`RunAgentActivity#build_runner_order`) keeps the filter as
  the final gate, because feasibility can drift during a run's lifetime
  (runner deleted, model deactivated). When the filter empties an order that
  had candidates, the run fails with `TierCapabilityDrifted` so operators
  can tell "was feasible, drifted" apart from "never feasible".
- **Enqueue/resume** (`CreateAgentRunActivity#validate_tier_capability!`)
  resolves feasibility immediately after model selection, before container
  provisioning burns a dispatch cycle, failing the run fast with a
  non-retryable `NoTierCapableRunner` configuration error. Paused runs,
  `analyze_issue` runs (they never dispatch through the tier filter), and
  runs with no resolvable dispatch candidates are deferred to dispatch.
- **Auto-pick** (`Automation::Strategies::AutoPick::DefaultCandidateSource`)
  excludes issues whose latest model selection pins a tier that no runner
  the project's owner has enabled for agent runs can satisfy, breaking the
  doomed-run re-pick loop. The exclusion is derived from live runner
  configuration on every pass, so it clears itself once a capable runner is
  configured.

`Runners::TierCapability#dispatch_candidates` mirrors the candidate
construction `build_runner_order` feeds its tier filter (bound runner or
intended agent type, configured fallbacks, container-executable keys,
default-runner fallback), minus attempt-time-only state (retry caps, quota
headroom, time windows). Its result may be a superset of the final dispatch
order, so callers use it to detect "no runner could ever satisfy this
tier" — never to assert an exact order.

When an automatic issue-scoped run has no tier-capable candidate, dispatch
fails before an attempt can be recorded. These configuration-infeasible
failures are tracked separately from runner execution failures: after the
project's per-issue failure limit is reached consecutively for the same goal,
the issue enters the existing retry-limited abandonment lane with a reason
that identifies the unsupported tier and directs the operator to repair runner
tier configuration or model preferences. A run with a recorded runner attempt
ends that consecutive dispatch-failure streak. This prevents auto-pick from
repeatedly dispatching an issue that cannot start while preserving the
provider-quality retry history for actual execution attempts.

The resolved model is passed explicitly to both preflight and execution through
agent-harness, including subscription-authenticated runners. Authentication
isolation remains in place; container defaults must not override the resolved
model. When a run has no model-selection record, an explicitly configured
mid-tier runner model supplies the execution default through the same
compatibility checks and attempt logging. Recovery must reject inactive catalog
models and preserve project model exclusions, required-model settings, and
provider routing restrictions before any provider execution.

Subscription runner health tests use the explicit mid-tier model when configured,
with the same compatibility resolution and credential isolation. Invalid model
configuration is surfaced instead of falling back to a different CLI default.

Smoke retries are bounded to the execution environment that produced the
timeout. Before retrying a timed-out smoke, the activity confirms that the
persisted environment reference still identifies that environment and the
connected environment is running. Cleanup may have removed or replaced the
environment while handling the first
timeout; that path records the original preflight timeout and diagnostics and
does not issue a second smoke against an invalidated container. Normal fallback
recovery may provision fresh infrastructure only for a later eligible runner.
An explicit `restart_provisioning_cycle: true` replaces the prior owned container
or persisted runner handle even if its liveness probe still reports running.
Replacement proceeds only after cleanup confirms the prior environment is gone;
an unconfirmed cleanup retains its durable reference for later recovery. The
prior lifetime is accounted before the new cycle starts. Ordinary Temporal
provision retries continue reusing a healthy environment.
That eligibility mirrors the loop's deleted/disabled/availability and
tier-model-resolution gates, while retaining the direct-outbound exception for
tier-resolution failures, so recovery never creates an environment that no
remaining runner can use.

## Durable Model Compatibility Recovery

An explicit provider rejection of a model for the configured authentication
starts bounded recovery on the same runner, with the same credentials. The
harness owns rejection classification and live model discovery inside the
execution environment. Static catalog compatibility is advisory when the
provider supports live verification; it must not prevent verification of a
configured subscription model. Actual successful preflight is the evidence
required to remember a replacement.

Paid filters discovered candidates through project required-model, exclusion,
provider-routing, and operator model-disable policies. It prefers suitable
same-tier alternatives, then permits another tier if necessary. Selection uses
the existing model selector with an explicitly bounded candidate pool; provider
recommendation supplies the fallback when selection cannot run. Discovery alone
does not establish compatibility. At most three replacement preflights per
runner per run are allowed, within the run's execution time budget. A further
failure falls through to normal runner fallback, with a visible diagnostic.

Verified replacements and actual rejections are persisted for the runner and
its auth/configuration identity, independently of catalog refreshes and process
lifetime. Replacements override the rejected tier mapping for future runs,
including when a replacement crosses tiers. They have no time-based expiry and
are reconsidered after a new model rejection or an explicit configuration/auth
change. Project restrictions are checked again on every use. Concurrent recovery
must not overwrite a newer configuration or a newer recovery decision.

Recovery never changes authentication mode or payment mode, reactivates an
operator-disabled model, or treats expired authentication, rate limits, transport
errors, or agent prose as a model rejection. An unsuccessful preflight cannot
become the durable selected model. Run attempts and logs identify rejected and
verified models and any tier change. A rejection during execution may retry
with the verified replacement; completed runs are never replayed automatically.

Each attempt can capture:

- the attempted runner,
- `resolved_model_id`,
- `resolved_provider_id`,
- resolution source,
- success/failure outcome,
- and any diagnostics.

This keeps fallback honest: analytics can see what actually ran, not only what
the primary selection preferred.

## Attempt execution identity

Each attempt retains the original selection separately from its per-runner
request and provider evidence. The receipt includes the requested tier, selected
model and provider, resolved runner connection, resolved model and provider,
the model and reasoning effort the launched attempt actually requests from
agent-harness, and the model reported by agent-harness. The request identity
comes from the same runtime that builds the execution plan, so a configured
runtime model that diverges from the selection (for example a Pi runner routed
through OpenRouter) is attributed to the attempt that used it. Attempts skipped
before launch record selection and resolution facts only. A reported model or
reasoning effort is `confirmed` only when agent-harness supplies it; absent
fields remain `unconfirmed`. The planned model is never substituted for a
missing reported model. `agent-harness` echoes the configured runtime model back
as `response.model`, so that value is Paid's own configuration and never counts
as a reported model; a reported model is only taken from what the harness parsed
out of the CLI output. Historical attempt rows remain unchanged when those facts
were not recorded.

Run details and provenance exports expose the ordered attempt history and final
execution identity. Token summaries remain aggregate receipts: `run_summary`
is measured harness evidence, `run_delta` is the non-overlapping billable
remainder after proxy measurements, and no new usage is created for a replay or
resume without a new harness response. Token usage is priced with the model the
attempt requested, so a fallback attempt is not billed at the rate card of the
originally selected model. Costs therefore stay with their recorded attempt
evidence rather than being attributed to the initial selection.

## Silent Claude Startup Diagnosis

A Claude main-agent startup timeout is not treated as proof of provider
silence when the command produced no stdout or stderr and the configured local
heartbeat was unreadable. The activity records only bounded timing and state
facts already produced by the execution watchdog: timeout type and limits,
elapsed time, output byte counts, heartbeat availability/path state, and the
`heartbeat_setup_unreadable` diagnosis. It does not retain prompts,
credentials, tool payloads, or raw provider output.

This diagnosis is an infrastructure execution failure, so it leaves the
runner circuit unchanged and continues to an eligible fallback using the
existing finite deadline. A readable heartbeat or any output retains the
ordinary timeout path; a dead container retains its existing infrastructure
failure path. The diagnosis therefore distinguishes an unreadable local
tool/heartbeat setup from provider silence without increasing startup limits
or bypassing smoke preflight.

## Provider Subscription Usage Limits

Provider-state classification is owned by `agent-harness`. When it reports a
structured subscription usage limit, `Activities::RunAgentActivity` records
the attempt as `rate_limited`, marks the affected `RunnerState` unavailable,
and continues through eligible fallback runners. A provider-supplied reset time
is used when present; otherwise the runner uses a bounded subscription-limit
retry window of 30 minutes. If every eligible runner is limited, the run is parked for that
recovery time rather than failed as an execution or preflight timeout.

Subscription usage limits and metered credit exhaustion are distinct outcomes.
The durable attempt diagnostics and user-facing explanation identify a
subscription usage limit without retaining credentials or raw provider bodies,
and subscription-limit notifications never instruct a user to top up a
metered balance. This contract depends on the public structured rate-limit
result from `agent-harness`; Paid does not parse provider CLI output or call a
provider endpoint directly.

## Codex Transcript Classification

Codex stdout is a mixed JSONL transcript: completed MCP calls and their
arguments, content, and structured content are task data, not provider
diagnostics. `Activities::RunAgentActivity` delegates Codex stdout and stderr
classification to the public `AgentHarness::Providers::Codex.classify_output_chunk`
contract. Terminal handling submits an unterminated final stdout record with
a newline to a fresh classifier buffer, rather than sending a whitespace-only
flush that the public classifier ignores. It retains the matched stdout error envelope, while
stderr remains a distinct provider diagnostic stream and retains its bounded
diagnostic context. A nil classification is only the absence of a recognized
provider signal; normal exit and outcome checks remain authoritative.

Only a harness-classified explicit provider error envelope or stderr diagnostic
may change provider state. The attempt records bounded provenance — stream,
category, classification event path, and a redacted terminal diagnostic — so
operators can distinguish the real cause from a truncated startup transcript.
This does not renew credentials, alter budgets or grants, replay work, or
change retry and cleanup policy.

## Accepted Divergence

RDR-034 described optional `selector_type: tier_only` and `model_pin` escape
hatches that were not implemented. The production path instead keeps the tier
as the durable contract while continuing to allow informative concrete-model
metadata where available.

## References

- `app/temporal/activities/run_agent_activity.rb`
- `app/temporal/activities/create_agent_run_activity.rb`
- `app/services/runners/tier_capability.rb`
- `app/models/model_selection.rb`
- `app/services/runners/resolve_tier_model.rb`

Preflight evidence is persisted before fallback or cleanup. A closed allowlist
retains structured harness categories, status/retry facts and normalized codes;
provider messages and payloads remain outside diagnostics. Smoke timeouts retain
the environment identity, retry count, and whether harness preflight passed.

The harness diagnostic allowlist includes public MiniMax normalized categories,
codes and the `provider_request` and `request_validation` stages. Dependency
adoption retains the existing isolated text corrections while incorporating
merged Claude usage-limit classification and MiniMax diagnostics; unrelated CLI
pins remain unchanged. A healthy preflight result alone does not prove a provider
request occurred: current GLM preflight may return a no-op result.

## Smoke retry after watchdog timeout

A watchdog timeout carries `container_stop_requested: true` once the watchdog
has selected a stop reason. Smoke retry rejects that environment immediately;
Docker can still report it running while its stop request is pending. Preserve
the first timeout and diagnostics, then recover fresh infrastructure through
the normal eligible-runner policy before executing a fallback.
Physical container inspection remains unchanged, and retry/deadline budgets
are not renewed.

## Timeout exit stop intent

Every execution timeout publishes its final watchdog stop intent after watchdog
teardown, including post-exec deadline and Docker API reclassification exits.
Smoke retries and provider fallback consume that final state before reusing
a container; unchanged live-container retry and execution budgets still apply.

## Runner failure evidence and idle deadlines

The smoke preflight checks authentication on both exit paths before shortening
diagnostics. Claude can report an authentication error in a result envelope
with a success subtype and a nonzero exit. Record the sanitized result and
try an eligible fallback before ending the run for expired authentication.
An authentication failure during main execution remains terminal because the
agent may already have changed the workspace.

Only the executing runner's abort patterns apply. A matching pattern stops a
stalled CLI, but quota backoff requires separate rate-limit evidence. OpenCode
JSONL tool output and assistant text can quote errors from the workspace.
Reassemble split stdout events before classification. Keep stderr separate
and measure output before filtering so retries still see prior activity.

OpenCode can spend a long time inside a tool without emitting output or
updating its configured heartbeat file. Treat its heartbeat as coarse and
use the existing coarse idle allowance. A missing file provides no activity
and leaves the wall-clock deadline in force.

## Preflight heartbeats

The complete runner preflight runs inside the existing periodic-heartbeat
boundary, including harness provider checks, CLI smoke retries and state repair.
The activity thread keeps the server lease alive while the worker thread
preserves Rails execution and tenant context. Cancellation propagates through
the same boundary. Preflight does not run main-output infinite-loop detection.
Heartbeat handling preserves configured smoke deadlines, retry counts, overall
execution budgets and workflow commands.

## Normalized preflight rate limits

Public harness preflight diagnostics may report a normalized `rate_limited`
code under a transient category. Paid maps that code to its existing cooldown
handling, preserving retry-after evidence. Subscription usage is recorded only
when the public result identifies it or uses the legacy subscription-limit
category; generic rate limits do not become subscription-limit claims.

## Cold CLI smoke allowance

Cheap harness authentication/version checks retain their ten-second deadline.
The container CLI smoke command uses a finite sixty-second default for every
runner, including proxy-backed subscription runners: cold CLI startup is part
of that wall-clock allowance. This reuses the established direct-outbound smoke
budget instead of treating a healthy proxy runner as failed merely because CLI
startup consumed ten seconds. Explicit runner smoke-timeout overrides remain
authoritative, including shorter values. Timeout classification, cleanup and
stop intent, selected-only routing, retry limits, cancellation and the overall
execution guardrail remain unchanged; a longer smoke allowance does not renew
an execution budget. Provider-specific command/output behavior stays in
`agent_harness`.

## Pre-start infrastructure failure

Before main-agent execution starts, a stopped, missing or never-provisioned
container is a technical prerequisite failure. Retain the sanitized attempt and
container diagnostics before cleanup, with a non-retryable
`PreStartInfrastructureFailed` activity outcome. A review-goal run retains the
actionable release condition on its run-level review receipt beside the terminal
result category. Do not send another provider into that environment or change
provider circuit state. Recovery requires verified environment repair and
normal admission, preserving finite budgets and history. A review still requires
a real qualified verdict. Exit 137 alone does not identify OOM or a signal
sender; unavailable terminal provenance stays unknown.

## Queue assignment lifecycle

New unowned queue entries retain requested runner/host constraints and privacy
requirements. Automatic choices are tentative until dispatch owns a claim and
admits the runner/host pair. `BindRunner` and the existing queue scheduler resolve
against current eligibility; deferral or a lost claim must not persist a tentative
assignment. Explicit selected-only constraints remain authoritative. Fresh retries
carry request intent and attempt provenance, not the previous admitted placement.

Startup and bounded resume preserve a recorded assignment when a workflow claim,
container, runner handle or worktree owns execution. A leftover host plan without
a claim or active resource does not establish ownership. Startup and resume
still validate runner eligibility before launch. This does not authorize rerouting
owned resources or relaxing privacy policy. Container placement follows
CONTAINER-RUNTIME-089; queue admission retains its existing concurrency and budget
authority. Unknown provider credits remain unknown.
