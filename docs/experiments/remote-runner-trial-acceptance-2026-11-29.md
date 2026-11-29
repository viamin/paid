# Remote runner trial acceptance — 2026-11-29

Tested HEAD: `244145b1b7deb3a39f035956af8f59e660db086b`, with uncommitted
workspace changes. Environment: Paid's development container and the Hetzner
Linux/amd64 runner. This is the available production-like acceptance environment;
the control plane has not been deployed to production.

## Changes exercised

- Selected-only runner routing prevents queue, execution, and rate-limit fallback.
  Provisioning excludes unrelated subscription credentials. Normal runs retain
  their fallback settings.
- Shared service configurations now create separate runtimes when the selected
  host differs. A composite foreign key enforces source-account ownership, and
  a unique index enforces one runtime per source and host. Existing local
  services remain available to local runs.
- Managed credential execution fails closed on lease timeout and attempts
  harvest when execution raises. Codex remote eligibility remains disabled.

The additive migration was applied to development and test databases. Its schema
dump adds only the runtime identity columns, indexes, and constraints relative
to the pre-migration workspace schema.

## Verification

Final focused batches passed:

- Service model, provisioning, service requests, project associations, and
  detection: 188 examples.
- Trigger tool, capacity-policy regression, managed materialization, and auth
  telemetry: 69 examples.
- Selected-only model validation and credential isolation: 3 examples.
- `bin/lint --changed` and `git diff --check` passed.

An expanded routing/queue run exposed tests inheriting the development Docker
storage probe. Queue tests now isolate that environment setting; the remaining
test that reset the stub was corrected and rerun. Runtime storage checks remain
enabled. The entire repository test suite was not run.

The coherence checker was run with nested worktrees and the CodeGraph cache
excluded from its recursive grep. It reported five pre-existing unresolved
CREATE-FEATURE/FEAT-NAME references and 115 uncovered gap specifications.
No actual Temporal history replay was performed; workflow commands were unchanged.

## Live trial

Run 32633 was cancelled after exposing a service placement defect: a remote
agent received endpoints for services running locally. Its agent container was
removed through normal cancellation cleanup.

After the fix, the next unclaimed work item became run 32645 for
`viamin/paid#5708`, using OpenCode GLM with the configured z.ai coding key and
`glm-5.3`, selected-only routing, explicit Hetzner placement, and no host fallback.

Observed during acceptance:

- Paid recorded the agent and both service runtimes on Hetzner.
- The remote Docker daemon showed the agent, PostgreSQL, and Redis running.
- Both service DNS names resolved inside the agent container.
- A PostgreSQL `SELECT 1` using the agent's application credentials returned `1`.
- Codex, Claude, Gemini, and Copilot subscription credential files were absent.
- No container ports were published on the remote host.
- Paid's `/up` returned HTTP 200 after worker reload.
- All 126 unfinished records in the restart snapshot remained present; none
  was newly failed at the post-restart check.

The run was still active at this snapshot. A completed agent run, opened PR,
merged PR, full egress-policy acceptance, and a live remote Codex subscription
run have not been demonstrated. Codex still requires remote credential
refresh/rotation acceptance before widening its eligibility gate.

## Later outcome and review corrections

Run 32645 subsequently failed with “Runner lacks required capabilities: host path
mounts.” Its persisted container working directory `/workspace` was being treated
as an explicit host bind mount. It did not demonstrate a completed GLM task or PR.
A subsequent retry was queued; its completion is not asserted here.

The review branch, based on the same HEAD above, adds regression coverage for that
workspace classification, retry placement/pin preservation, deleted selected
runners, service reference counting after project unlink, stopped runtime host
identity, callback health paths, repeated network creation, input labels,
navigation, and preserving execution errors when credential harvest also fails.
These are isolated devcontainer tests, not evidence of a fresh live remote run.
The month-long comparison remains unstarted. DigitalOcean, remote Codex, full
egress isolation, and end-to-end agent-to-PR acceptance remain outstanding.

Review findings corrected:

| Priority | Failure | Correction |
| --- | --- | --- |
| P1 | Persisted `/workspace` rejected remote execution | Share named-volume classification between requirements and run specs; preserve rejection of distinct host paths |
| P1 | Retries could lose the pin or explicit host | Preserve both defaults; expose changes in the retry form; require a replacement for a deleted pinned runner |
| P1 | Deleted pinned runner could resolve to a default | Fail before admission and exclude default execution/credential candidates |
| P1 | Project unlink hid live service consumers | Count actual runtime references within the account |
| P1 | Stopped runtime could resolve cleanup locally | Retain immutable runtime host identity |
| P1 | Harvest failure masked the execution exception | Attempt harvest but preserve the original execution error |
| P1 | Turbo discarded the one-time server key response | Use a normal browser submission and focus the labeled copy field |
| P2 | Callback probe checked an intentionally unpublished root | Probe `/up` for base URLs with bounded requests and strict HTTP 200 |
| P2 | Repeated network creation invalidated a healthy host | Verify the existing network on a create conflict |
| P2 | Setup controls and results were hard to find | Add navigation, input labels/padding, scrollable inventory/status tables, phone-width layout, and inline accessible feedback |

The additive schema dump also contains trigger ordering changes produced by the
schema dumper; their SQL definitions are unchanged.

Review verification in isolated worktree databases:

- Routing, queue, model, provisioning, managed credentials, requests, and Temporal
  activity batch: **2,068 examples, 0 failures**.
- Setup helpers, service provisioning, host requests, and browser acceptance:
  **143 examples, 0 failures**.
- Final retry edge cases and viewport acceptance: **5 examples, 0 failures**.
- The earlier broad batch passed 350 non-request examples. Its request failures
  came from inheriting the operating environment's Docker backing-store probe;
  the successful rerun explicitly set `PAID_DOCKER_BACKING_STORE_PROBE_PATH=''`.
  This isolates unit tests from the host probe; application storage guards remain
  enabled.
- Chromium exercised one-time key generation and phone-width layout. Viewport
  acceptance checked 1440×1000 and 390×844. Build assets were copied from the
  development checkout into the ignored worktree build directory for these checks.
- Changed-file lint and staged secret scan passed. The secret scanner initially
  matched a private-key placeholder; the placeholder was replaced with plain
  instructions. No scanner exception was added.

These focused batches overlap. They are not a full repository test run or a
Temporal history replay. Live acceptance gates above remain open.

Implementation reviewed at `4bd8afce2cc7d0770174f5f407118662d6094c1f`, based
on `0025e982f` after integration with the manual-review fix. The broad batches
above ran before that rebase; the overlapping MCP tool and final request edge
cases were rerun afterward: **48 examples, 0 failures**. The final simplicity
pass retained existing runtime, policy, and credential boundaries without adding
provider wrappers or dependencies. Coherence still reports the same five missing
spec IDs and 115 uncovered gaps described above.

## GLM retry: coding succeeded, PR closeout pending

On November 29, run 32658 used the selected OpenCode GLM-5.3 runner on Hetzner.
Its Temporal history records successful coding with changes and output, followed
by a successful push of `79b47fe256d6c9b1cc0ba518eb5af5c9546af86f`. The remote
branch head was checked against that SHA. The original workflow completed after
parking the run for source-closure recovery; workflow completion alone is not
AgentRun success.

The run remains `waiting_recovery`, with no PR. Source-closure assessment timed
out through the normal recovery path. At the diagnostic snapshot, two automatic
recovery claims and one operator claim had been used; the next automatic job was
deferred while investigating. Counters and assessment gates were not reset or
bypassed. Failed recovery containers were cleaned up.

A minimal GLM request returned `OK` in 18.71 seconds. A diagnostic containing the
full approximately 20 KB input as opaque data returned `OK` in 30.03 seconds.
Actual source-closure assessment still timed out at 180 seconds, including a
diagnostic executed on Hetzner. These probes establish connectivity, not a valid
assessment or completed task. No diagnostic response was persisted as acceptance
evidence. A temporary 90-second primary allowance also failed and was removed.

The installed agent-harness 0.46.3 does not implement OpenCode `tools: :none`;
it also allows the CLI to generate a title through an additional model call. A
candidate upstream native text-agent fix passed 2,995 harness examples with the
contract-pinned OpenCode 1.19.6 CLI. It has not been integrated into the operating
Paid environment, and equivalent live configuration did not resolve the
180-second assessment timeout. No end-to-end success is claimed.
