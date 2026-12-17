# Temporal worker stall acceptance — 2026-11-27

## Environment and source

The Paid devcontainer is the available operating environment. No production
system is deployed. Evidence below was collected on Linux arm64 with Ruby
3.4.13; the native bridge was built with Rust 1.100.1 and protoc 34.0.

- Paid base: `3497e0f4bc5d929ea05123cb1d4860ca02cf78bc`.
- Candidate branch: `fix/temporal-worker-stall`.
- SDK source: `a49ec2218474991a94ee2bb3cd47194d2bbf98b1`
  in `viamin/sdk-ruby`, based on SDK 1.12.0.
- Core source: `0bf830696a9952bd56629983b8dda373503d4bc3`.
- Compiled bridge SHA-256:
  `c8e6a9e8b9180d5bf0864bc3f1eaba80e88ef22b236cc655b22486e9fc516c0b`.

The live checkout also contains the unmerged
[PR #5603](https://github.com/viamin/paid/pull/5603) overlay and additional
GoodJob shutdown edits. Those changes were preserved. A clean-main baseline
was not run. The isolated SDK reproduction does not load Rails or that overlay.

## Failure evidence

Thirteen runs created in the preceding 24 hours had been marked `timeout` by
the stale-run detector; eight had no `started_at`. This includes provisioning
failures, so these rows do not establish thirteen agent execution overruns.

The first poll worker stopped publishing readiness heartbeats at 19:03 UTC.
The poll queue subsequently held approximately 820 workflow tasks and 124
activities. Run 32076 provisioned its container but its `CheckProxyHealth`
activity never started before the 600-second schedule-to-start timeout.
Failure publication and cleanup coordination on the same queue also stalled.

Native backtraces established a lock cycle: a Ruby activity heartbeat retained
the GVL while waiting for Core's outstanding-activity mutex; Core held that
mutex while waiting for a Ruby custom-slot notification. The SDK reactor and
other Ruby threads could not acquire the GVL. Released SDK 1.12.0 reproduced
this failure in a bounded subprocess, which exceeded its 120-second deadline.

The agent worker separately looped inside GC marking. Read-only traversal of
Ruby's global GC-root list encountered an existing node again after eleven
steps. SDK 1.9.0's custom-slot permits use the foreign-thread cleanup mechanism
corrected by [sdk-ruby#569](https://github.com/temporalio/sdk-ruby/pull/569).
That known defect matches the observed GC corruption and earlier native crash.

The existing JSON 3 constraint excludes the newer SDK's supported JSON 2
requirement. Adoption therefore changes both the SDK and JSON resolution.

## Correction and checks

The source pin includes the deferred GC cleanup and the heartbeat bridge
correction proposed in [sdk-ruby#699](https://github.com/temporalio/sdk-ruby/pull/699).
A second source-only loader correction supports RubyGems' flat Cargo-extension
installation path. Paid explicitly retains fixed pollers, provisions source
build prerequisites, and activates Bundler before worker readiness helpers.
An unbundled entrypoint test failed on the early JSON activation and passed
when the boot order was corrected.

The corrected native lifecycle subprocess completed 32 workflows with remote
and local activities, GC and heartbeat contention, workflow cancellation, and
exclusive admission-lock recovery. The SDK's new regression passed in both
thread and fiber modes: two runs and 32 assertions. All eight custom-slot tests
passed on an unchanged repeat, with 82 assertions. An initial run hit the
existing simple test's reservation/release count assertion (19 versus 18);
the corresponding released-SDK test also passed when checked separately.

Paid's focused suite passed 68 examples with frozen Bundler resolution,
covering admission, the native lifecycle, payload conversion, saved workflow
replay, setup, observability, and unbundled boot. The run used seed 27696
and completed in 17.56 seconds after loading files.

## Live recovery

Restarting the original workers restored agent execution temporarily. The poll
worker later stalled in the same native heartbeat call. Replacing that process
also stopped the development supervisor's other processes, requiring a full
stack restart. The first patched launch exposed the JSON boot-order conflict;
the corrected entrypoint then started successfully.

At 22:17 UTC, poll PID 584769 and agent PID 584770 both published fresh
heartbeats. Their process maps identified the corrected bridge in the durable,
ignored SDK checkout under `.worktrees/temporal-sdk-heartbeat-source/`.
Fifteen projects had refreshed `last_polled_at` within five minutes, `/up`
returned HTTP 200, and run 32081 completed at 22:11:25 UTC with PR 5527.
The workers' boot observation names Paid base `3497e0f4...` and development
digest `691dbe2a8ec827fa9ff252e8cdb1f45b5c3e9773f25427a71913bcb78b516383`.
Subsequent lockfile normalization changes packaging metadata, not the loaded
SDK source or bridge artifact; it does not establish a new worker boot identity.

## Limits

The full Paid and SDK suites, Rust Clippy, cold Git-gem installation, Docker
image builds, and other architectures were not verified locally. Native
lifecycle acceptance covers the SDK boundary, not arbitrary agent task quality.
The source pin remains temporary pending an upstream release containing the
heartbeat correction. Replace it with a released native gem and remove the
source-build bootstrap when that release is adopted.

## 2026-12-17 re-verification

### Upstream released-fix status

No released fix exists as of 2026-12-17. Ruby SDK v1.13.0 (2026-12-08, Core
0.14.0) contains no heartbeat/custom-slot correction: its release notes list
none, [PR #699](https://github.com/temporalio/sdk-ruby/pull/699) remains
closed without review or merge, no upstream issue tracks the lock inversion,
and targeted source inspection of sdk-ruby main (`bf0a336a`, 2026-12-16)
still records heartbeats synchronously under the GVL while Core main still
evaluates `permit.into_used` under the outstanding-activity map lock. The
source pin therefore remains the dependency path; adopting v1.13.0 would
reintroduce the cycle.

### Operating-profile reproduction at the exact poll profile

`spec/fixtures/worker_admission_operating_profile.rb` (#5552 outcome 1) runs
the poll-role operating profile — workflow slots 4, activity slots 2,
pollers 4/2 — through the real `Activities::BaseActivity`
`with_periodic_heartbeat` helper (activity thread heartbeating while a
worker thread executes the body, the observed FetchIssues shape) with the
real payload converter, booting the full application in a bounded
subprocess. With the pinned bridge it completed 24 interleaved workflows
plus 8 newly queued post-overlap workflows and released its admission lock
(`TEMPORAL-ORCHESTRATION-036`).

### Failing-first A/B evidence

The same poll-profile harness (the real Paid custom slot supplier, an
activity with the periodic-heartbeat structure, sustained 120 seconds of
continuous heartbeat/task-arrival interleaving, external process deadline):

- Pinned SDK (source pin with the GVL-release correction): completed 1864
  workflows plus post-overlap work, exit 0.
- Released SDK v1.13.0: two independent runs each exceeded the 200-second
  deadline with no result, and the wedged process survived a direct
  SIGTERM — a functioning worker treats TERM as graceful shutdown, while a
  Ruby process whose GVL is held inside the native heartbeat call cannot
  run signal handlers. This reproduces the #5552 lock inversion on the
  current release.

### Poll progress classification and bounded recovery

`TemporalWorkers::ClassifyPollProgress` (#5552 outcome 4) now separates a
live process from a polling role: `progressing`, `long_task`, `stalled`,
`no_server_work`, `process_down`, or `unknown`, from readiness observations,
persisted poll progress and server-observed activity heartbeats. A verified
stalled poll worker — alive under a fresh inventory, no progress, no
activity heartbeats, running server-owned poll work — publishes exactly one
bounded recovery: an admission-aware restart of the poll role only.
Unknown ownership, locally unverifiable readiness and server visibility
failures classify `unknown` and authorize no stop; a locally verified dead
worker classifies `process_down` without a recovery. Legitimate long
activities stay `long_task`. `PollWorkflowHealthCheckJob` records the
classification next to its existing per-project workflow recovery
(`TEMPORAL-ORCHESTRATION-037`).
