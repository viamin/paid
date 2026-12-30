# Agent runs and outstanding work

[AgentLifecycle.tla](AgentLifecycle.tla) checks the proposed
[AGENT-RETRY-020](../../docs/intent/agent-run-retry-contract/agent-run-retry-contract-specs.md)
contract. A request can survive a run finishing or being cancelled. TLC follows
the request through admission, execution, retry, PR review and merge. The
[review verification model](../review-verification/README.md) covers the
separate crash window inside review.

## Running TLC

Use Java and the TLA+ tools jar. From the worktree root, run all checks with
the jar's absolute path. The script checks the specific expected violation for
each counterexample and requires the proposed configurations to pass.

```sh
TLA2TOOLS=/path/to/tla2tools.jar sh formal/agent-runs/check.sh
```

To see the cancellation trace directly, run this from `formal/agent-runs`.
Use another configuration name to inspect a different scenario.

```sh
java -cp "$TLA2TOOLS" tlc2.TLC -noGenerateSpecTE -config Replacement.cfg AgentLifecycle.tla
```

## Profiles and boundaries

`Live` uses the devcontainer's viamin/paid project 19 settings on 2026-12-29.
The phase rollout is enabled. The ten switches below are independent in
`Matrix`. `AllOn` and `AllOff` set all ten together. Every scenario starts
with a request already outstanding. A disabled feature with no request
creates no obligation. An existing request at a disabled boundary needs
a manual handoff under the proposed contract.

| Model switch | Paid setting | Live |
| --- | --- | --- |
| auto_pick | auto_pick_enabled | On |
| auto_enhance | auto_enhance_enabled | Off |
| auto_scan_prs | auto_scan_prs | On |
| auto_fix_merge_conflicts | auto_fix_merge_conflicts | On |
| auto_merge | auto_merge_mode for a Paid-authored PR | all |
| automation_on_label | automation_on_label_enabled | On |
| retry_failed_manual_runs | retry_failed_manual_runs | On |
| issue_preparation | Issue preparation phase | Off |
| coding | Coding phase | On |
| merge | Merge phase | On |

[Phase mapping](../../app/services/automation/phases.rb) and
[feature activation](../../app/services/automation/feature_activation.rb)
determine eligibility. The ordinary issue path uses auto-pick. A trusted
auto-pick label can independently trigger admission, subject to the coding
phase. Preparation requires both its phase and auto-enhance. Disabled
preparation selects direct implementation. Manual retries retain manual
authority. A separate case withdraws coding after a claim.

The model holds other settings fixed. The project is unpaused, TDD is off,
the source is trusted and there is no continuation grant, competing owner,
upstream restriction or skip label. Discovery, operations, release, deployment,
security scans and human-authored PRs are outside this slice.
`fix_conflict` and `merge` describe work stages. A conflict repair uses a
PR-scoped run. The model ends at merge and abstracts the merge checks.

## What TLC checks

- `NoSilentStall` requires eventual completion or an Inbox entry for every
  outstanding request. A scheduler sweep can run repeatedly and change only
  a polling bit. Weak fairness applies to system steps. Users may ignore
  an Inbox item forever. Deadlock checking is off for those waits and completion.
- `InboxActionable` requires notification and an enabled command for the
  specific reason. `RestartUnblocks` requires that command to leave the
  Inbox and enter work without resetting the automatic counter.
- `Authorized` checks automatic queueing, execution and merge. A human
  command includes the necessary approval or prerequisite repair.
- `PreserveWork` requires inspection of the original result. If inspection
  finds no artifact, fresh coding requires a separate explicit authorization.
- `RecoveryBudget` and `OperatorLimit` keep automatic and operator recovery
  separate. Renewing an exhausted operator allowance requires explicit approval.

The model reaches all 13 [AgentRun statuses](../../app/models/agent_run.rb).
A claim is still `queued`. A parked `rate_limited` run still owns its
slot. `retried` transfers responsibility to a successor. A completed run
can still owe the next delivery stage. The separate `inbox` step retains
the last run status. `none` means no run exists yet.

Each scenario isolates one lineage. The automatic failure limit is ten,
manual retries three, stale requeues two, ordinary rate-limit requeues five
and automatic source-closure attempts twenty for Paid. Operator recovery
has five attempts. The five capacity or host deferrals use the Rails threshold
and do not consume the ordinary retry budget. Timers are abstracted to due
events. A stale pause can requeue, while clarification requires an answer.
An authorized operator dispatch can succeed, and inspection and recovery can
return another actionable stop. The model does not simulate every failure
after manual dispatch or prove delivery of real notifications.

## Baseline counterexamples

Each configuration isolates a specific condition with `Repair = FALSE`.
The first seven violate `NoSilentStall`. The last two violate
`InboxActionable`. The other configurations use `Repair = TRUE` to test
proposed transitions. Commands in the model describe required behavior,
not necessarily existing UI controls.

| Configuration | Counterexample | Proposed action |
| --- | --- | --- |
| Held | A timeout with observable work prevents admission. Polling repeats. | Inspect the original work |
| Replacement | A separate automatic trigger queues a replacement. Dequeue cancels it against the same source. | Stop reseeding and inspect the source |
| MissingJob | A past-due recovery marker survives without a job or claim. | Reconcile the marker and request authorized recovery |
| Capacity | Sustained denial alternates queued and rate limited without charging the ordinary counter. | Assign capacity and resume |
| NoHost | No host matches and there is no requirements error. The run remains unclaimed. | Restore host eligibility and resume |
| PausedPR | A paused PR defers its queued repair indefinitely. | Unpause and resume |
| Revoked | A phase is withdrawn before execution. Re-seeding waits for permission. | Start manually |
| PausedOwner | Recovery is visible but the paused issue denies operator recovery. | Unpause and request recovery |
| Exhausted | Both recovery allowances are exhausted. No operator retry is available. | Approve additional recovery |

With recovery enabled, the fifth host or capacity denial parks the original
run in `paused`. Explicit resume resets only the deferral counter. A paused
PR keeps the original queued run and automatic authority. The missing-job
case models a branch mismatch. A separate `MissingDelivery` case models an
eligible transient failure with automatic allowance remaining. An operator
approval at the limit preserves the five spent attempts and represents one
additional authorized attempt. The model saturates that counter at five.

The capacity, host, paused PR, revoked phase and exhausted operator cases
are conditional examples. They assume the blocker persists, polling continues
and no independent trigger or notification resolves it. The model does not
establish that these conditions currently affect a live request.

## Devcontainer observations

Read-only checks on 2026-12-29 used the local development checkout at
`030cd82af3785f1eb5f8b419bccaa27b80cf1ee8` with local changes. No
production deployment was involved. The Paid project had four
`waiting_recovery` runs and no queued, running, paused or rate-limited runs.

- **Paid #5534** was unpaused and returned by the auto-pick candidate query.
  Run 37768 timed out at the time limit without a result SHA. The issue's
  admission hold returned that run as produced work. The owner's Inbox
  had no matching entry. Compare [admission](../../app/services/issues/enqueue_eligible.rb)
  and [idle timeout recovery](../../app/services/agent_runs/idle_timeout_recovery.rb).
- **Paid #6234** was paused and had the trusted automation label. Eighteen
  automatic non-auto-pick replacements were cancelled in 24 hours against
  run 34617. The latest was 38832. The owner's Inbox had no matching entry.
  The [dequeue check](../../app/services/agent_runs/recheck_issue_eligibility.rb)
  explains the cancellation. The exact trigger for each replacement was
  not established.
- **agent-harness #548** had a schedule marker on run 30326 dated
  2026-11-21 02:22:07 UTC. There was no active claim, unfinished GoodJob
  recovery job or matching Inbox entry. The public status was scheduled
  with action wait. The run had already spent 11 attempts against the
  current automatic limit of five. The [sweep](../../app/jobs/partial_closeout_projection_reconciliation_sweep_job.rb)
  excludes non-null retry timestamps from Inbox reconciliation. The
  [automatic candidate query](../../app/services/partial_closeouts/source_closure_recovery.rb)
  also excludes them. The [status](../../app/services/partial_closeouts/source_closure_recovery_status.rb)
  gives scheduled precedence over branch mismatch. The cause of the lost
  schedule is unknown.
- **Paid #5863** had an action-required Inbox entry for run 32268, but
  the owner's recovery status returned no action because the issue was
  paused. The model checks the recovery command itself. The operator can
  change the pause separately. Runs 36177 and 37779 had exhausted automatic
  recovery but still offered operator recovery.

## Verification

TLC from TLA+ tools 1.8.0, build 52a6ba2, ran on Temurin 21.0.13.1 in
the devcontainer. All nine negative checks produced the expected violations.
All four proposed configurations passed with no states left to explore.

| Configuration | Flag combinations | Distinct states |
| --- | ---: | ---: |
| Live | 1 | 985 |
| AllOn | 1 | 993 |
| AllOff | 1 | 488 |
| Matrix | 1,024 | 617,664 |

The counterexamples describe the pre-fix baseline. The development checkout
now contains recovery controls for these cases. The model also checks the
desired manual handoff for disabled features, which is broader than the
implemented controls. In Rails, restoring a prerequisite can require a
separate settings change. TLC does not check Rails authorization, notification
delivery or interface availability.
