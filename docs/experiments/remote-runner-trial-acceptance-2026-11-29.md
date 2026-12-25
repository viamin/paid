# Remote runner trial acceptance — 2026-11-29

Initial tested HEAD: `244145b1b7deb3a39f035956af8f59e660db086b`, with uncommitted
workspace changes. Environment: Paid's development container and the Hetzner
Linux/amd64 runner. This is the available production-like acceptance environment;
the control plane has not been deployed to production.

Current result: run **32658 completed** and opened [draft PR #5909](https://github.com/viamin/paid/pull/5909).
The final verification below supersedes the earlier pending snapshots.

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
At this initial snapshot, no actual Temporal history replay was performed;
workflow commands were unchanged. Later budget verification below includes
actual history replays.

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

The original RubyGems agent-harness 0.46.3 ignored OpenCode `tools: :none` and
allowed an extra model call for title generation. A native text-only profile
produced a contract-valid full assessment on Hetzner in **344.74 seconds**.
The original CLI profile later exited successfully after **401.34 seconds** but
returned no assessment text. Exit code 0 alone is not acceptance evidence.

Paid now pins immutable upstream correction
`bae4f87b55b277791288c14ef96ea30293a238b8`
([agent-harness #585](https://github.com/viamin/agent-harness/pull/585)). It retains
the installed OpenCode 1.19.5 contract. Its full harness suite passed **2,995
examples** and Standard with that exact CLI. A real CLI loopback test checks one
request, no tools, preserved privacy routing, and returned text. The upstream PR
also integrates current main; **83 examples** and changed-file Standard passed
with that branch's OpenCode 1.19.6 contract. Paid remains pinned to the older
compatibility commit until a containing release can be adopted deliberately.

New source-closure commands allow 420 seconds for the primary within a
480-second shared request budget, a 540-second activity deadline, and a
1,800-second schedule deadline for three attempts. Registered patch guards
retain older commands and request budgets. Recovery limits and semantic
validation remain unchanged. The disposable text container's existing ten-minute
TTL exceeds the new request budget.

Budget verification in the isolated review worktree passed **304 examples**,
including saved workflow histories, plus **74 overlapping examples** for the
final cases. The actual original trial history (127 events) and recovery history
(37 events) replayed successfully with the branch's Temporal SDK 1.9.0. With the
pinned harness dependency, **119 focused Paid examples** passed. Changed Ruby
lint and commit hooks passed; coherence retains its baseline five missing IDs
and 115 uncovered gaps. Bundler pruned unused generic Nokogiri/mini_portile2
lock entries; platform-specific versions and listed platforms remain unchanged.

Reviewed implementation revisions are `ae40fbda3` (budget) and `c87e759dc`
(dependency pin), synced into the operating development workspace. That workspace
also contains unrelated changes, including Temporal SDK 1.12.0. This is the only
operating control plane; no separate production environment is claimed.

The first worker reload snapshot contained 125 unfinished runs. No records went
missing, but run 32665 exhausted RunAgent heartbeat retries during the reload
window and became failed. It had observable work and no automatic retry job; no blind
retry or counter reset was performed. It must not be described as a
failure-free restart.
The later agent-worker-only reload snapshot contained 121 unfinished runs and
showed no missing or newly failed records at its post-restart check.

Recovery workflow `source-closure-recovery-32658-4` started through the existing
scheduler with the extended budget input. Its recorded assessment deadlines are
540/1,800 seconds with three activity attempts. This consumes the third automatic
claim; the operator claim remains used. No claim counters were reset. The final
verification follows.

## Final GLM verification

Fresh database and Temporal reads verified run **32658 completed**, using final
runner `runner:7` (OpenCode GLM-5.3), with normal PR publication:

- [Draft PR #5909](https://github.com/viamin/paid/pull/5909) has head
  `79b47fe256d6c9b1cc0ba518eb5af5c9546af86f`, matching the pushed coding result.
- The source-closure activity completed in **291.84 seconds** on its first
  activity attempt in this recovery workflow. The persisted assessment has five
  criteria, three gaps, and complete input coverage. Those gaps remain tracked;
  this is not proof that the source issue is fully closed.
- `source-closure-recovery-32658-4` completed with 71 history events. PR creation,
  reconciliation, post-publication steps, and cleanup used the normal workflow.
  The completed 71-event history also replayed successfully against the review
  branch with Temporal SDK 1.9.0, covering the new patch-marker path.
- Paid cleared the trial container ID and service references. The remote Docker
  daemon no longer listed recovery container `eea995c33c0b`; the trial's local
  disposable assessment container was also removed. Unrelated containers were not
  removed to obtain a clean result.
- The PR is open and draft, not merged. Full runtime network isolation, Codex
  subscription rotation, DigitalOcean, and the 30-day clock remain unverified.

The operating code includes reviewed revisions `ae40fbda3` and `c87e759dc` plus
the immutable harness correction above. This completes the first remote GLM
agent-to-PR test in the development control plane. It is not a production
deployment or a completed provider comparison.

## Follow-up code review

The review corrected five reproduced defects:

- Ambient OpenCode configuration and session flags could bypass tool-free text
  execution. Fresh private agents, enforced inline configuration, rejected session
  flags, and positional prompt delimiters close those paths.
- Selected-only text assessments could materialize a fallback or explicit override.
  The request boundary now requires the saved runner before resolving credentials.
- Browser Back restored the one-time server private key from Turbo history. Its
  section is now temporary; a browser regression verifies it disappears.
- Managed-auth harvest used a caller's rescued exception as execution state, and
  cleanup diagnostics could replace the real failure. Explicit operation state
  preserves execution/cancellation errors and exposes harvest failure after success.
- Account service teardown encountered the configured source before its dependent
  runtime. Runtime children are now destroyed first; direct source deletion remains
  restricted.

The harness fix is upstream draft #585 at `9f46d52`, backported to immutable
`5d17cb49f4e4a44d5dfeaec74d040b333b9aadfb`. It retains harness 0.46.3 and
OpenCode 1.19.5 in Paid. The compatibility suite passed **3,002 examples** and
Standard, including real pinned-CLI loopback tests with conflicting project, global
JSONC, and inline configuration. Current-main harness 0.46.9/OpenCode 1.19.6 also
passed **3,002 examples**. Paid browser/request/navigation checks passed **24
examples**. Each defect had a failing regression before its correction.

These are isolated devcontainer checks, not a new live GLM acceptance run. The
completed run above used the previous harness pin. Active workers were not
restarted during this review. A managed security scan rejected the linked worktree
before starting; security conclusions here come from direct source and regression
review. Full network, subscription, and provider-comparison gates remain open.

Final Paid checks at `39149ad56` passed **183 examples**, covering service runtime
models, managed-auth lease cleanup, text routing, and source-closure fallback
selection. All three actual histories (127, 37, and 71 events) replayed under the
new pin with Temporal SDK 1.9.0. Changed Ruby lint, staged secret scan, Markdown,
instruction navigation, and ERB hooks passed. Coherence retains the existing five
missing IDs and 115 uncovered gaps. The full repository suite was not run.

The operating workspace received the named-path corrections and the new harness
pin without a restart. A cold Bundler check resolved harness 0.46.3 at the new
commit; the root lock retained Temporal 1.12.0 and JSON 2.21.2. Source installation
does not establish that existing worker processes have loaded the new harness.
