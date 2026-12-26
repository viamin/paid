# Subscription runner acceptance — 2026-11-29

The devcontainer remains the only operating control plane. This check follows the
remote GLM trial; it does not establish a production deployment.

## Scope and findings

The operator reports that Claude Code agent runs work, but Paid's native Runner
Logins flow fails. Existing devcontainer login is a separate working path and is
not acceptance for the isolated browser-login container.

An inert Docker probe reproduced the browser-login transport defect: the legacy
stdin/TTY exec emitted its ready prompt, returned no final exit status, and did
not deliver a synthetic authorization code. No network or credentials were used.
The login service now uses the existing upgraded stdin transport with TTY support
and a finite session deadline. When the command exits, its input-copy thread is
released even if the caller's pipe remains open.

Credential parsing and host refresh scheduling also ignored numeric native Claude
expiry, while auth health interpreted milliseconds as seconds. A shared parser
now handles native milliseconds, second-based imports, and ISO dates. This is a
separate reproduced defect; it does not establish the cause of the reported login
failure or contradict the operator's working agent runs.

## Verification

- Before correction, the expiry batch ran 11 examples with three failures.
- After correction, 54 auth/login/transport examples passed, including the native
  expiry and host-refresh cases; a selected provisioning context was included.
- Four real-Docker transport examples passed, then passed again after test cleanup.
  They cover large input, quiet completion, early command exit, and interactive
  code delivery with the input pipe kept open. Probe containers were removed.
- Changed-file Ruby lint passed. Full repository tests were not run.
- A separate fresh-CLI initiation probe reported Claude Code 2.1.323, but omitted
  the login service's root initialization of its private tmpfs. Its early failure
  is inconclusive and is not recorded as native-flow acceptance. Its container
  was removed; no host credentials or model calls were used.

The walkthrough implementation was developed on `fix/subscription-runner-acceptance`
from `6eeb660ae`. The independent review branch, `fix/claude-native-login-review`,
was first based on main `0025e982f80720193acf3e26982998e8214e9fd6`; the
published branch includes main `8655337da3618090f8ba18af30a74fd9ad2168ca` and
does not change dependency pins. Named-path fixes are also applied to the shared
development workspace.
No dependency pins or worker processes were changed.

## Remaining acceptance

1. Start a fresh Claude flow through Operations → Runner Logins → Claude Code.
   Confirm a complete browser URL, submit the code through Paid, and verify that
   the flow stores a managed credential. Keep codes and tokens out of reports.
2. Verify a selected-only Claude subscription smoke test reports managed auth,
   followed by a normal agent run. Existing host-forwarded success is distinct.
3. Codex currently has a valid managed subscription credential. Remote placement
   remains gated off. Prove remote lease/refresh/harvest, identity/generation
   rejection, cancellation, and physical cleanup before widening eligibility.
4. Coordinate live acceptance with the concurrent native-build operator; do not
   interrupt active workers or bypass capacity and credential leases.

## OAuth URL capture and sign-in controls

A fresh operator attempt reached the provider's sign-in error page. Non-secret
inspection found terminal escape sequences appended to the stored OAuth state;
an older captured URL was truncated. The capture regex had accepted a URL before
its output chunk was complete and treated terminal formatting as URL content.
The parser excludes terminal formatting and waits for whitespace or a terminal
control boundary terminating the complete URL, preserving query values across
chunks. Existing failed sessions
must be replaced; their stored URLs are not repaired or reused.

The page now provides **Open Claude sign-in** in a new tab, protected against
opener/referrer access, plus **Copy URL** with accessible success/failure feedback.
Clipboard failures do not log the OAuth URL and direct the user to the sign-in
link or manual copying. No native auth parameters or provider endpoints changed.

The focused service/request suite reproduced three failures in 29 examples before
correction, then passed all **29 examples**. Node checks verified clipboard success,
denied permission, and an unavailable clipboard API. Full browser-consent and
credential-capture acceptance still requires the operator's fresh login attempt.

## Stalled sessions and web recovery

Two operator attempts remained starting with no saved URL, submitted code, or
captured credential. Containers and native CLI processes were alive, but the
Redis liveness marker expired. Puma thread dumps showed the heartbeat waiting
on the Redis connection monitor behind a blocking code read. Login network waits
and periodic sleeps also held Rails executor/reload protection and database
connections, blocking web requests when application reload was requested. A native
URL ending in terminal controls without a newline exposed another parser stall.

Blocking code reads now use a dedicated Redis connection. Only short application
callbacks enter the executor and tenant context, reloading the current session;
I/O, queue waits, and sleeps run outside those leases. Unexpected worker failure
fails the session and cleans up the process. Cleanup still removes the container
if Redis cleanup fails, and late/unknown process completion cannot capture a
credential for an already failed session. The URL parser accepts terminal control
boundaries without retaining their bytes. Docker hardening options now reach
HostConfig; root initialization retains CHOWN for private tmpfs ownership.

Before correction, the focused batch ran **18 examples with four failures**. The
expanded service/coordination/submission/request batch passed **43 examples**. A
final deadline-context adjustment passed its focused example; Ruby lint passed.
An exact Claude Code **2.1.323** fresh-container initiation probe captured a sign-in
URL with no host credentials. Inspection confirmed read-only rootfs, zero effective
CLI capabilities, and no-new-privileges. It was intentionally stopped before
browser consent (exit 137), and its container was physically removed. This proves
initiation, not completed authentication or token exchange.

Both stalled, unsubmitted sessions were marked failed and their containers
removed; credentials were unchanged. Normal web-only restarts restored HTTP 200
and adopted the fix. The job, poll, and agent worker identities remained unchanged. No agent worker was
restarted and no dependency pin changed. Full browser login was still pending at this checkpoint; the operator
completion result follows.

## Native Claude browser completion and navigation

The operator completed a fresh browser login through Paid. A read-only check
confirmed the session was completed, its code had been submitted, and its managed
RunnerCredential existed. The corresponding login container was physically
absent. This establishes native browser capture; managed agent execution and
Codex remote acceptance remain separate checks.

Submission now uses a 303 redirect to a confirmation-in-progress screen with no
code form. Starting and authorizing screens refresh every two seconds while
visible, stop their timer when detached, and replace browser history rather than
adding polling entries. Completed sessions redirect to the normalized originating
path or provider credential management with success feedback. Awaiting-code and
failed pages do not refresh automatically. No browser login repeat is required
for the credential already captured.

Before correction, the focused navigation suite had three failures in 19
examples. All **19 request examples** then passed, including safe-origin return,
rejection of an unsafe stored return target, confirmation UI, and preservation of
the editable code form. Node checks passed for refresh/history replacement,
hidden-tab pause, and disconnection. JavaScript lint/build and Ruby lint passed.

## Independent PR review

The review branch targets main `0025e982f80720193acf3e26982998e8214e9fd6`
and preserves its published agent-harness **0.46.3** pin. It includes a standalone
[native-login guide](../guides/claude-managed-login.md); the remote trial guide
remains owned by the trial change.

Review corrected these cases:

- Missing/non-string access or unknown/expired credential expiry could replace a
  usable canonical credential. Capture now requires a valid native credential.
- A session write failure could leave its credential replacement committed.
  Credential, session, and completion audit writes now share a savepoint, including
  when the caller already has an open transaction.
- A delayed successful process could capture after the session deadline. The
  final state/deadline check now occurs under the session row lock.
- An orphaned expired confirmation page could poll indefinitely. It now displays
  expiration and a restart action, with no status timer.

The pre-fix service example results reproduced four capture failures in 24
examples; the post-suite wrapper was terminated and is not counted as a completed
verification run. On a newly created, empty, isolated test database, the final
focused suite passed **171 examples** across login, submission, navigation,
credential parsing, auth health, provider contracts, stdin transport, and Claude
provisioning/refresh. Ruby lint (14 files), JavaScript lint/build, and whitespace
checks passed. Coherence retains five baseline missing IDs and 115 uncovered gaps.
The full repository suite was not run. The earlier four real-Docker stdin checks
cover the unchanged transport implementation. No live credentials entered tests,
and no new provider/model call or worker restart was performed for this review.

Simplicity review retained the existing provider status interface, Turbo submission
state, shared Docker transport, and bounded polling controller. No new dependency,
migration, auth transport, or credential store was added. The nested savepoint is
intentional: a caller handling a session write failure cannot retain a partially
updated credential.

The operator's successful native browser capture predates these final review
guards. Managed agent-run acceptance and Codex remote eligibility remain separate
uncompleted checks; source installation is not proof of a worker reload.

The 171-example check ran on `1bb342b7ab1cf17e7758bc5555a52d1ea336692c`.
Rebasing onto the two subsequent CI/test-only main commits left every changed
Claude runtime and focused test file identical. No test pass is inferred for the
unrun upstream activity or workflow-configuration tests.

## Hetzner Claude trial queued

At 19:57 UTC, selected-only Claude subscription run **32757** was queued for
`viamin/paid` issue **#5709**, replacing unclaimed queued run 32551 through the
normal cancel/trigger interfaces under a row lock. Its explicit host selection is
`hetzner-trial`; fallback is disabled. The operating control plane is the shared,
dirty development workspace at base `0025e982f80720193acf3e26982998e8214e9fd6`,
including the reviewed Claude changes. This is not an immutable deployment test.

Preflight selected an active managed Claude credential and found only Hetzner
compatible, with no placement errors. Remote mTLS Docker inventory succeeded and
showed no running containers. Normal admission reported `project_hard_ceiling`;
local active runs and all capacity limits were preserved. At that check, run 32757 was
queued, without a container or workflow. Credential selection and successful
queueing do not prove Claude execution. Managed-auth provenance, remote tool use,
result capture, and physical cleanup remain pending.

## Managed Claude execution on Hetzner

Selected-only run **32757** for `viamin/paid` issue **#5709** reached
`hetzner-trial` after normal project capacity became available. It materialized
only the managed Claude credential. The CLI returned `Not logged in` with zero
API duration; no successful model execution is claimed. The normal workflow
removed its container, confirmed independently by Docker's missing-container
response.

A network-disabled, credential-free remote probe reproduced a private config
tmpfs owned by root with mode `0700`; agent UID 1001 could not write. Provisioning
omitted this directory from both ownership setup paths. Managed writes also
ignored the Docker exit status and could report success without saving the file.
An ownership correction using trusted root initialization made the directory
writable by the agent while its effective capabilities stayed zero. Probe
containers were removed. The first probe lacked root directory-traversal
capability and could not apply the correction; it is not counted as a positive
fix check.

Provisioning now includes Claude in batched and fallback ownership setup,
requires a known successful file-write exit status, and creates new credential
files under `umask 077`. Errors expose neither credential contents nor raw command
output. Before correction, three focused regressions failed. After correction,
**387 provisioning examples passed**, including failed and indeterminate writes.
The tested development worktree is based on `e86e28f22aad1aa34431383f526549d5d571b4d7`
with the named follow-up changes; this is not a production deployment.

At the source-install checkpoint, agent-worker adoption and a fresh managed
Claude execution remained pending. Bounded project scheduling pauses restored
their own state; no active coding run was interrupted.

## Live managed-auth retest

On 2026-11-29, the shared development workspace remained at base
`0025e982f80720193acf3e26982998e8214e9fd6` with the named Claude provisioning
changes from `d83b94c432abe3f9fe6d5f25e3721b8bfca616d7` and host-scoped
admission changes from `c6d8265bb6a1971f57ecbe1678b1e835ab7dc221`, reconciled
with the workspace's dependency-build reservations. This is a dirty-workspace
acceptance run, not an immutable release or production deployment.

After the existing read-only reviews finished, the agent worker exited normally
and restarted alone. New Ruby PID 3269116 reported ready at **22:05:54 UTC**.
Web, GoodJob, the polling worker, and asset/tunnel processes retained their PIDs.
The admission lock was held from 22:05:11 to 22:06:28; its release and restoration
of the project scheduling pause were verified. No running coding work was killed.

The original issue #5709 had closed. Normal cancel/trigger/retry interfaces instead
replaced unclaimed source run **32576** with selected-only Claude run **32782** for
open issue **#5746**, explicitly on `hetzner-trial` without runner fallback. Its
recorded resource host and Docker container both resolve to Hetzner.

Managed-auth telemetry reports `managed`. Agent UID 1001 owns the Claude directory
with mode `0700` and the credential file with mode `0600`; no credential contents
were printed. The provider preflight returned a successful real Claude response
(`is_error: false`, API duration 1780 ms, positive token usage). The subsequent
Claude process executed build tools in the remote container. The main response
finished successfully after 65 turns, with positive token usage and no runner
switch or API fallback. It produced pushed commit
`5acb3facdadb8b88afd4063a71c1a78add149914`.

At 22:13 UTC the same project had **three local create-PR reservations plus one
Hetzner create-PR reservation**, with a configured project limit of **three per
host** and user limit of four. The normal fresh queue dispatcher admitted these
runs without increasing either setting. This is live host-isolation evidence;
background GoodJob code adoption remains a separate rollout step.

Run 32782 failed at 22:26:16 UTC during partial-closeout assessment. The harness
raised `AuthMismatchError`: this text assessment selected Anthropic's API
transport, which requires an API key, despite the configured subscription
credential. This is a transport mismatch, not evidence that the working OAuth
credential needs reconnecting. The successful coding result is not a full
workflow pass.

The commit is preserved. No associated pull request was found at the checkpoint;
the stopped remote container is retained for normal artifact recovery. The
subscription text-transport correction remains isolated pending review and
coordinated adoption. Publication, physical removal, and credential
refresh/rotation acceptance remain unverified.

### Isolated closeout assessment retest

At 23:41 UTC, an isolated operator used harness
`9d79ae0950238000606b58fcd105ecbd363b3b8e` and the Paid caller changes from
`5f5c4493cb`. Its private bundle changed only the harness ref from the shared
workspace's dependency lock. Shared dependency files and workers were not
changed. The implementation and dependency selection are published on
`fix/claude-subscription-assessment` at
`1eafdd9804044e37bc2226f7e00a5cfb9332ed83`; harness review is
[agent-harness #590](https://github.com/viamin/agent-harness/pull/590).

Normal admission allowed the selected Hetzner host for a 1 CPU, 1 GiB text
container. The controller used idle scheduling and CPUlimit at 45%, with a
half-CPU budget including launcher overhead; the physical check retained the
same 1 CPU and 4 GiB control-plane reserve. The actual assessment had a 120-second
request budget. It returned a valid assessment of six criteria and two remaining
gaps. The gaps were retained, not treated as completed work. Synthetic fixed-JSON
probes were not accepted as evidence of assessment success.

The assessment container `4d24108df8d2` was observed running on Hetzner. After the
request, an independent exact-ID inspection returned no such object, and the
remote standalone-text container inventory was empty. The local controller and
CPUlimit processes also exited. This verifies isolated text execution and
physical cleanup, not shared-worker adoption or source PR publication.

Run 32782 remains failed and its commit remains unchanged. The public
source-closure recovery action accepts only `waiting_recovery` runs, so it cannot
resume this terminal failure. No status, workflow history, or retry counter was
rewritten. A separately queued local follow-up is not Claude trial evidence.
