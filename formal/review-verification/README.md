# Review verification after a worker crash

This model starts with a single open PR. A no-change follow-up has captured
trusted review threads and stored a pending assessment. The question is
whether a lost assessment can keep the PR parked even as polling continues.

## What the two configurations check

**Current.cfg** isolates the crash with a fixed head and unchanged feedback.
[MarkAgentRunCompleteActivity](../../app/temporal/activities/mark_agent_run_complete_activity.rb)
records pending evidence before the [workflow](../../app/temporal/workflows/agent_execution_workflow.rb)
requests assessment. The [scanner](../../app/temporal/activities/scan_paid_prs_activity.rb)
parks matching feedback. Before the fix, the verification retry job
accepted unavailable results and skipped pending ones. The model assumes no
other work or independent trigger arrives. It permits a crash that leaves
no surviving activity or redelivery to complete the assessment.

**Recovery.cfg** checks the recovery policy. Once an assessment loses its
owner, a scan can enqueue a bounded retry. The model treats the loss of
ownership as an observed expiry. It abstracts the backoff timer into
eventual eligibility. An inconclusive assessment may admit one automatic
focused follow-up. A worker must check the current head and feedback before
resolving. A changed scope invalidates the old evidence.

The model treats notification and pause as one durable transition. Every
reachable Inbox state must enable its advertised action. An explicit restart
preserves the automatic allowances. A changed scope forces fresh verification
before a follow-up can use prior evidence. A head-only change with unchanged
inconclusive feedback keeps the original hold. The model charges retries on
claim, checks withdrawal before dispatch and resolution, and permits a
crash after authorization but before the resolution receipt.

| Inbox reason | User action | Work resumed |
| --- | --- | --- |
| Verification attempts exhausted | Retry verification | Assess the captured feedback again |
| Required evidence unavailable | Recheck evidence | Fetch and assess current evidence |
| Focused follow-up exhausted | Restart follow-up | Start an explicit follow-up for the same scope |
| Resolution unconfirmed | Review resolution | Reassess the unresolved evidence |
| Automation withdrawn | Reauthorize | Resume with renewed permission |

## Properties and assumptions

- `NoSilentStall` requires every active state to eventually reach resolution
  or a notified Inbox pause. The user may leave an Inbox item unanswered.
- `InboxActionable` and `RestartUnblocks` check the reason, notification,
  enabled action, and transition back to work.
- `SingleClaim` and `BoundedAdmission` check exclusive ownership and the
  automatic allowances. `FreshResolution` checks the captured scope.

Weak fairness requires continuously enabled scanning, dispatch and worker
steps to make progress. A worker may repeatedly crash. User actions have no
fairness requirement. The bounds cover two workers, three automatic retries,
one focused follow-up per scope, and at most one change each to head and
feedback. The model assumes the PR remains eligible and the Inbox can
publish the pause atomically. It does not check delivery failures, stale
lease detection, other Inbox lanes, or the Rails implementation itself.

## Run TLC

From this directory, set `TLA2TOOLS_JAR` to the absolute path of the TLC jar.
Use a temporary directory for generated state files.

```sh
scratch=$(mktemp -d)
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -noGenerateSpecTE -metadir "$scratch/current" -config Current.cfg ReviewVerification.tla
java -cp "$TLA2TOOLS_JAR" tlc2.TLC -noGenerateSpecTE -metadir "$scratch/recovery" -dump "$scratch/states" -config Recovery.cfg ReviewVerification.tla
```

The first command should report a `NoSilentStall` counterexample and exit
with status 13. The second should pass. Deadlock checking is disabled because
resolution and an unanswered Inbox item can legitimately have no further
work. The temporal property checks progress outside those states.

## Checked results

Development container, 2026-12-29, worktree based on `030cd82af3` with
local model changes. TLC from TLA+ tools v1.8.0, build `52a6ba2`, ran on
Temurin 21.0.13.1.

- **Current** explored 5 distinct states. The counterexample was
  `Init → Crash → Scan → Scan`, with the last two scans repeating. The
  scan pulse changes, but the assessment stays pending with no owner,
  retries or notification.
- **Recovery** explored 1,754 distinct states with zero violations.
  TLC checked each reachable pause for an enabled restart.

The development checkout uses a 15-minute grace period and checks the
workflow owner before claiming pending verification. An explicit retry on
the run page starts a new follow-up. The model abstracts that operator
decision and the new run into a restart of the same outstanding request.
