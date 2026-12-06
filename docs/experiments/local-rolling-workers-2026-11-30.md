# Local rolling worker verification — 2026-11-30

Tracking: [#5920](https://github.com/viamin/paid/issues/5920).
Walkthrough: [local rolling workers](../guides/local-rolling-workers.md).

## Initial tested source and environment

Base: `d513d1a3881f8288da0cd72cdd10fff9fd5bbf69`, with the uncommitted
`fix/rolling-temporal-workers` changes. The runtime, tests and guide patch before
this report has SHA-256
`8f59ce8412fc3c143a60bffcd8ef441168258519353a4c1d2fd96d60ad89b911`.
Its 16 named paths were copied to the main workspace with preimage checks,
backups and byte comparison; unrelated changes and the main index were retained.
This is local devcontainer acceptance, not a production deployment.

## Initial results

- Main workspace: 39 focused RSpec examples, zero failures, seed 37995.
  Includes shared execution/poll budgets, process-exit lease release, private
  readiness, drain behavior and the existing shutdown contract.
- Handoff controller: 17 Python cases, zero failures. Covers durable timeout,
  partial retirement, rollback, source/process replacement, foreign requests,
  unsupported workers, workflow compatibility confirmation and clean-source
  binding. A four-process Linux fixture verifies that a live admission owner
  survives timeout and pidfd retirement affects only the exact old processes
  after that owner releases its lock.
- SDK acceptance at 04:43 UTC: Temporal SDK 1.12.0 and cached CLI 1.10.1,
  private in-memory server, 32 actual workflows with shared workflow, remote
  activity, local activity and poll budgets. Heartbeat/GC contention,
  cancellation and final admission-lock release passed. The test ran under
  one-CPU affinity and idle scheduling after a fresh two-CPU/five-GiB headroom
  check. Exit 0; an independent process scan found no remaining test CLI.
- Existing admission controller/cohort/consumer checks passed earlier in the
  same worktree (38 examples including the then-current focused cases).
- `bin/lint --staged`, explicit worker-entry RuboCop and Python syntax checks
  passed. Coherence reports five pre-existing reverse-orphan IDs:
  `CREATE-FEATURE-001` through `004`, and `FEAT-NAME-001`. Their definitions
  are also absent from the base revision; no new orphan ID was introduced.

## Review fixes and verification

The review delta before this report has SHA-256
`1a6a036118bad95758c670a1556fd8e0f7128900ec114004b94d8827b1ddb645` against the initial working patch above. Five substantial findings were
reproduced and corrected:

| Finding | Correction |
| --- | --- |
| Copied readiness or a replaced gate could authorize stopping an active worker. | Bind readiness to its actual path and gate inode; controllers do not create missing live gates, and suppliers never renew against a replacement inode. |
| Missing or replaced lease files could create a second hardware budget. | Persist pool UUIDs and lease inode manifests; verify producer/controller identities and fail closed on changed files. Shared pool capability is version 2. |
| Resume could miss workers that appeared after initial discovery. | Revalidate the complete cohort on resume, before retirement and before completion. |
| Recovery could send a second TERM and trigger forced exit. | Persist per-instance signal intent before TERM; uncertain delivery requires inspection, not blind resending. |
| A later handoff could retire the replacement needed by an unfinished one. | Retain per-pool handoff ownership across controller exits until completion or rollback. |

Malformed metadata and unknown journal phases now produce deferred responses.
Source-check subprocesses use the remaining observation budget. Shared poll
leases are checked before scanning execution leases, avoiding unnecessary file
operations when the poll budget is full. Failed admission emits one structured
warning while preserving admitted work.

Verification after the fixes:

- Final focused run: 44 RSpec examples, zero failures, seed 32008. This includes
  a Ruby-producer/Python-controller identity contract and the exhausted-poll
  performance regression.
- Controller regression suite: 24 cases, zero failures, including the
  four-process Linux handoff fixture and the reproduced review failures.
- Broader admission/controller/cohort/consumer/shutdown run: 46 examples,
  zero failures, seed 40689, before the final extra performance example.
- Revised shared-pool SDK fixture: 32 actual workflows passed at 05:27 UTC,
  with heartbeat/GC contention, cancellation and admission release. Exit 0;
  no test CLI remained. The one-CPU fixture used fresh combined three-CPU/
  six-GiB headroom accounting for the other coordinated task. Its four Ruby
  input hashes remained unchanged after execution.
- Lint and syntax checks passed. The same five pre-existing coherence orphan
  IDs remain; they are not new findings from this patch.

The simplicity pass kept the existing supervisor and SDK admission boundaries.
It added identities and durable ownership to the existing file protocol rather
than adding another deployment service. Live operating rollout/rollback remains
unrun, as described below.

## Remaining operating acceptance

No operating worker was stopped, restarted or cancelled by this change. The
current legacy workers need a one-time ordinary drained adoption before they
can share slot budgets. An operating rolling update and rollback with active
agent CLIs have not been run. No recorded history replay was performed; this
change does not alter workflow commands or retries. Web and GoodJob adoption
remain separate from the Temporal handoff.

Both generations must retain clean, fixed source checkouts and sufficient
bootstrap memory/database connections. Shared file locks apply to colocated
Linux workers, not distributed machines. Existing application and execution-host
capacity limits remain in force.

The simplicity pass retained existing SDK admission fences and Overmind
supervision, with standard-library file locks and pidfd signals. No new service,
package dependency, alternate queue, workflow reset or CLI-cancellation path was
introduced. The issue remains excluded from auto-pick with `tracking` and open
until the later implementation PR merges with `Closes #5920`.

## Updater integration acceptance — 2026-12-02

Tracking: [#6000](https://github.com/viamin/paid/issues/6000). Generation ownership
is integrated with `bin/dev-update`, automatic update routing and primary
supervisor startup. The review branch starts at migration-ordering revision
`9cf9bd78d0d18969a025bd7b6993d3ae676c524a` and preserves the merged recovery
executor guard from `504764416cca65900f41b251e953f63fcb27f5e6`.

The local devcontainer is the operating acceptance environment. The combined
main-workspace updater, supervisor, handoff and automatic-update suite passed
121 examples with no failures (seed 64515) on main revision `504764416` plus
the named working patch. The final launch-intent and prompt-sync follow-up passed 18 Python
cases and its focused RSpec wrapper. Cases cover pending admission, rollback,
retirement, native drain acknowledgement, startup configuration, connection
headroom and uncertain launch recovery. Ruby lint and explicit ShellCheck
passed. Coherence retains the five baseline reverse-orphan IDs listed above.

Read-only operating memory and PostgreSQL connection headroom checks passed.
No replacement was booted, and operating poll/agent PIDs 3601309/3601308 were
preserved; `/up` returned HTTP 200. Source hashes and the tested main revision
are recorded in the private local acceptance receipt under `tmp/`.

Live operating rollout and rollback with active agent CLIs remain unrun.
Initial legacy, dirty-source or non-isolated supervisors require one drained
bootstrap. Replacement checkouts, launch/stop intent and journals remain
available for recovery; uncertain launches are not blindly repeated. No
activity was cancelled, deadline extended, or worker concurrency increased.

## Operating acceptance reconciliation — 2026-12-04

The earlier “unrun” statements above describe the November 30 and December 2
preflight snapshots. Later devcontainer receipts establish the operating
handoff and rollback below. They do not attest deployment of PR #6002's exact
head or the separate accepted-main executor transition in #6074.

- On December 2 at 23:22:50 UTC, generation `41f15c59` at source `7e83814b`
  reported agent PID 1802965/start ticks 16421910 with one active activity.
  Its predecessor `743b876e` at `6edfc6cf` had closed admission. Both shared
  the same execution and poll pool identities. A controlled kernel admission
  lock kept the predecessor available for the rollback exercise; it did not
  fabricate an SDK task or execution allowance.
- The retained generation-local log records real Paid run 33597 provisioning
  and a successful CLI exit after 719155 milliseconds. The tenant-scoped run
  record independently reports successful Codex main-agent execution with
  287970 output characters and result commit
  `66510cdf431b70e52be4ac995be8d6a08ba523f4`. The run completed at
  23:37:53 UTC without cancellation. Its RunAgent phase finished at 23:37:19.
- The handoff journal reached `rolled_back`, recording termination intent only
  for replacement PIDs 1802965/1802966 with their original start ticks. The
  acceptance driver recorded the original generation active again at
  23:37:25, then completed a normal forward snapshot to `fe973f28`.
  A later overlap receipt at 23:54:48 records real active runs 33580 and 33572
  on the old and new agent processes during a forward handoff.
- The controller, admission supplier and readiness implementation used by
  these receipts match the corresponding reviewed rolling-worker components
  in accepted main. Later updater snapshot and recovery routing changes are
  separately covered by #6002's five-file, 155-example qualification. The
  original process/controller and 32-workflow SDK fixture results above retain
  their stated scope; they are not new executions on the December 4 tree.

Evidence is retained under `tmp/worker-snapshot-6050-live/` and the generation
`41f15c59ef65485f8c4a4b04a79c98db` handoff directory. The isolated generation log
SHA-256 is `739460bdd522e686dc87c2dec3dda2c033a6832fccc724e62b544015e55ff31f`.
A December 4 read-only Temporal history lookup returned NOT_FOUND; no
history-based activity-worker identity is claimed. The evidence establishes
active work surviving the handoff/rollback interval, without asserting that
the CLI belonged to the retired process. Recorded-history replay remains
unrun. Web, GoodJob and exact accepted-main executor adoption remain separate.
