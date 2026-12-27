# Review dependency capability proposal

Status: architectural direction approved by the owner on 2026-11-29 against
proposal revision c07d05237. The detailed design and consolidated LID progression were approved on
2026-11-29; no runtime
selection or review policy changed.

## Observed problem

The bounded preparation fix for #5398 shipped in PR #5431. Review #32545
for PR #5899 and review #32605 for PR #5902 subsequently submitted truthful
limited reviews after their single 120-second frozen bundle install timed out.
Neither review executed local tests or supplied clean-review authorization.
Repeating those runs against the same environment does not repair capability.

The available development agent image is
`sha256:85a97f0ee3795c764d628eb5bd1f6f3dcad544356cba9ae34321f50fbf094e41`,
Linux/ARM64. A disposable nonroot, network-disabled, read-only metadata probe on
2026-11-29 reported UID1001, aarch64, Ruby3.4.13 and Bundler4.0.14. Cargo,
rustc, protoc and `/usr/lib/llvm-*/lib/libclang.so*` were absent. The probe
container was removed and its absence independently checked.

Normal provisioning sets `BUNDLE_PATH=/tmp/bundle` and
`BUNDLE_APP_CONFIG=/tmp/bundle-config`. No reusable locked project dependency
environment is selected by that path. The image's successful build is not
evidence that it can install or test PR #5899's source-built Temporal SDK.
Its install timeout log does not identify the exact stalled gem, so native
compilation is not asserted to have caused that particular timeout.

PR #5899 pins SDK a49ec2218474991a94ee2bb3cd47194d2bbf98b1 and includes a
native-build bootstrap. The ordinary agent image omits the tools it needs.
The isolated baseline accepted under #5358 remains useful environment evidence
for its older SDK/Core pair; it does not prove this newer pair or a review
container's capability.

## Recommended direction

Prepare an opt-in project dependency image in an isolated, independently bounded
build, then select its immutable identity for an authorized review. Bind it to
the project, Gemfile/lockfile contents, Ruby/platform, base image and build recipe.
The review still checks its actual locked bundle before tests. An absent or
mismatched identity follows the existing unavailable path; it never falls back
to an unrelated environment and claims coverage.

The build must use public inputs without provider credentials, Docker socket
access or host execution of repository installation code. Its resource and time
limits need explicit admission before implementation. Failed builds retain their
terminal evidence and receive no automatic retry. Selection and invalidation
must be exposed through the existing operator/tool surfaces, not private DB
patches. Per-run writes remain isolated; no shared writable bundle crosses runs.

This changes environment preparation, not review authority, acceptance mapping
approval, worker adoption or the 120-second in-review installation allowance.
The first pilot is disabled by default and limited to Paid's reviewed dependency
identity. It does not change the global `paid-agent:latest` image.

## Alternatives

| Approach | Benefit | Cost or limitation |
| --- | --- | --- |
| Project dependency image (recommended) | Reuses native build output with inspectable identity and isolated run writes | Needs explicit build admission, image selection and invalidation contracts |
| Job-local preparation in every review | Avoids reusable artifact lifecycle | Repeats expensive compilation; the current finite setup window is already insufficient |
| Continue limited reviews | Existing path accurately reports missing capability | Leaves local native validation and clean-review requirements unsatisfied |

A shared writable cache is not proposed because it would couple concurrent runs'
dependency state. Increasing the review timeout alone would not supply missing
native tools or establish artifact provenance.

## Minimum validation before a new review

1. Measure a real isolated build for the exact #5899 dependency identity,
   retaining source/tool hashes, image identity, limits, terminal result and cleanup.
2. Verify a fresh nonroot isolated container passes `bundle check` and executes
   focused native lifecycle/worker-boot tests at the actual PR head. Record
   exactly which tests ran; CI and historical source acceptance remain separate.
3. Verify mismatched locks/platforms, missing tools, failed/stalled builds and
   exhausted preparation fail closed without budget renewal or retry loops.
4. Submit one authorized current-head review using the supported prepared-image
   path, preserving its actual local-test and publication evidence.

The approved direction is reconciled into the HLD and the container-runtime
LLD. The detailed design reuses `AgentImage`, binds repository-local dependencies
and separates local image IDs from published OCI identities. The approved preparation ceiling is 900 seconds, one CPU, 2 GiB RAM and
128 PIDs. EARS and implementation proceed together under the owner's
consolidated phase approval. Architectural approval does not itself dispatch a review,
restart workers or approve acceptance mappings.

A fresh supported capacity observation at 04:41:40UTC on 2026-11-29 reported
12,684,042,240 bytes of memory budget. The physical backing-storage observation
was unavailable with `backing_storage_probe_unverified`. This is not a build
admission or proof of adequate disk space. The detailed design requires that
missing observation to defer preparation.

## Related integration work

PR #5902 fixes review dispatch identity and is labeled `paid-automation`.
Its current CI failure consists of the two PgHero observation-clock examples
already fixed in #5899. Preserve that existing fix and revalidate after the
prerequisite integrates rather than duplicating it in the dispatch patch.

The acceptance mappings for #5293 and #5306 remain blocked by fresh assessments
and their runtime dependencies, including #5326. None were approved or replayed.

## Implementation and bounded build result

Draft [PR #5905](https://github.com/viamin/paid/pull/5905) implements the approved
pilot and is stacked on #5902. The implementation regression run passed 422
examples; the timeout/dispatch follow-up passed 113. Lint and normal commit hooks
passed. These checks do not establish a usable native dependency image.

A real private devcontainer build of #5899 head
`f3b3c57f71642cd7b7987cccf9ff24aca27f33f0` installed native tools and reached
`temporalio_bridge` compilation. Build 4 started at 05:55:17UTC on 2026-11-29 and
recorded terminal failure at 06:10:22UTC after the 900-second deadline. Its receipt
retains `Docker::Error::TimeoutError`, `attempt_consumed: true` and
`cleanup_verified: true`; an independent Docker inspect also confirmed absence.
No local image was committed, so fresh-checkout native/boot tests, OCI publication
and the authorized current-head review have not run. Earlier failed attempts
remain intact; no unchanged retry or operating adoption was started.

The next build requires a revised finite resource plan. Any approved limits must
be part of its recipe identity; approval must not reset or renew a spent record.
CONTAINER-RUNTIME-070 remains an operating gate.

## Code review corrections

The review of #5905 at `324565e7a` traced build admission, background delivery,
Docker transport, image registration, normal provisioning and post-clone
verification. Substantive corrections are covered by regression tests:

- Prepared gems move from `/tmp/bundle` to
  `/opt/paid-review-dependencies/bundle`; the normal review tmpfs previously
  hid the built dependencies. Selected reviews enforce their read-only root,
  capability and privilege settings through Docker HostConfig.
- Phase output is capped during streaming, before Docker buffers an unlimited
  log in Paid. Transport failures retain partial sanitized diagnostics and
  explicitly incomplete hashes rather than losing the failed phase.
- Enqueue failures release unspent reservations as deferred; renewed queue
  entries retain their latest queue time and archived deferral reason without
  displaying stale failure or cleanup state. Reconciliation handles expired
  queued work even when an earlier deferral had verified cleanup.
- Build reservation serializes with normal queue admission. Pending builds
  also reserve provisioning-rate permits without inventing execution starts.
- Before repository installation, build-container egress is restricted to
  public HTTP/HTTPS with private/reserved IPv4 destinations denied and IPv6
  disabled. Failure to establish this policy stops before repository execution.
- Lockfile path dependencies outside the fully hashed vendor tree are refused
  before build admission, including absolute and escaping paths.

A synthetic gem probe used a fresh nonroot container with a read-only root and
`/tmp` tmpfs. The image-backed bundle passed `bundle check` and loaded the gem;
Docker Engine exec receipts independently confirmed completion and exit zero.
The installed Docker SDK also propagated an output-limit interruption after
2,097,153 bytes. A separate daemon metadata probe confirmed top-level security
flags are ignored while HostConfig flags are enforced. All probe containers and
the synthetic image were removed with independent absence evidence. A root-helper
probe additionally reproduced failed mount ownership setup with the intended
NET_RAW-only set, then verified ownership/file initialization with CHOWN,
DAC_OVERRIDE and FOWNER retained for trusted root execs. The agent still ran
with UID 1001, zero effective capabilities, no-new-privileges and a read-only
root. A separate egress probe verified its disposable private HTTP fixture was
reachable before filtering and blocked afterward, while public HTTP/HTTPS
returned 301/200. The installer ran as UID 1001 with zero effective capabilities,
no-new-privileges and IPv6 disabled. No operating service data was queried.
Receipts
remain under `.git/paid-review-dependency-20261129/review-*-probe*.json`.

These probes are environment/transport checks. They do not renew the failed
native build, run native SDK acceptance, publish an image or authorize rollout.
The default-off pilot and CONTAINER-RUNTIME-070 gate remain in place.

Validation after review corrections: 773 regression examples passed (seed
61513), including all 385 provisioning examples. After the build-only egress
correction, all 53 prepared-image service/model examples passed (seed 28082),
and the real bounded egress probe passed with verified cleanup. Successful SDK build, native/boot tests, publication and current-head review
evidence remain missing. The preserved failed preparation does not close the
operating gate.

## Goal continuation and integration order

Main `0025e982f` merged #5903, which supplies review PR identity, cross-goal
collision checks and the PgHero clock correction. Those capabilities supersede
PR #5902's implementation prerequisite. #5905 can target main directly without
waiting for the SDK pin in #5899. Integration retained main's stronger review
guards and the prepared-image parameter; the combined trigger/base-tool/registry,
image-tool and scan slice passed 116 examples (seed 21201).

The SDK owner confirmed #5899 head
`dcd0a05737b327730c2ef571e0a0a991bfdb0efa` and no planned dependency-input changes.
An independent Git-object comparison matched all 59 retained dependency input
hashes and the complete vendor file set against the failed `f3b3c57f7` build.
Earlier failures remain terminal with verified cleanup and no local image.

A fresh read at 07:59:59UTC reported 17,607,081,984 bytes of available VM memory
and 74,097,221,632 bytes free on the verified Docker backing store. The operating
local infrastructure rate is zero. Admission must recheck these observations
before a new build; this snapshot grants no execution authority.

The approved resource revision is 1,800 seconds for preparation and a
1,830-second job backstop, retaining one CPU, 2 GiB RAM, 128 PIDs, the output
ceiling and network isolation. The owner explicitly approved one new build for
`dcd0a05737b327730c2ef571e0a0a991bfdb0efa`, subject to fresh admission. A new
identity binds the revised limits; no failed row is reset. Reconciliation uses
each retained receipt's original ceiling, so the increase does not extend spent
900-second attempts.

The next usable artifact must be built for operating project 19 through its
normal preparation record, rather than importing private project 2's diagnostic
history. Preparation authorization must be separable from review-selection
enablement so the image can be built and verified while selection remains off.
Only after build, fresh nonroot native/boot checks and exact publication can an
explicitly authorized current-head pilot review proceed. General rollout and
SDK worker adoption remain separate, evidence-gated steps.

## Approved preparation bootstrap

Local implementation `f8e3190e7` separates preparation/registration from review
selection and applies the approved 1,800/1,830-second ceilings. The focused
preparation slice passed 61 examples (seed 57246); flag and trigger regressions
passed another 59 (seed 57832). Lint passed. Coherence still reports the five
existing reverse orphans and 116 unchecked gaps, including the operating pilot.

The two named additive receipt migrations, `20261129044832` and
`20261129052959`, completed in `paid_development` at 08:19UTC. The operator ran
from a separate immutable checkout in the existing development app container,
using its existing encrypted configuration through the normal Rails key-file
lookup. No secret was copied into a build, no shared source file was replaced,
and no worker was restarted. Routine schema dumping was suppressed; the feature
schema had already been generated and checked in its private test database.

Admission at 08:20:43UTC denied `project_hard_ceiling` with three active runs;
Docker sampling additionally reported `container_sample_failed`. Both flags
remain off and the approved native attempt remains unspent. The older operating
queue code does not yet account for build receipts, so preparation also needs
verified queue coordination before execution. The public #5905 head/base remain
unchanged while review run 32660 is live. These are preparation records, not
native acceptance, publication, adoption or issue-closeout evidence.

The normal operating project's GitHub client subsequently read all 59 inputs
at `dcd0a0573` successfully (08:24:17UTC); its sorted input-map SHA-256 is
`a9042f267b576acb40d25bce16b5e83e296d96d701b7088ea667864f894aeec4`.

After 148 capacity examples passed (seed 59270), a preview applied only the new
build model and four previously clean capacity files at 08:28:27UTC. Before/after
hashes are retained. This changes no SDK pin, workflow or review-selection flag.
The operating GoodJob worker disables development reloading, however: normal
post-preview queue jobs completed without issuing build-reservation count
queries. Source preview is not worker-adoption evidence. No restart or build
occurred; reservation adoption must be coordinated before preparation.

Review 32660 and its Temporal execution completed. Its static review found that
reconciling a deferred build could consume its unspent identity. Two regressions
failed before correction; 20 reconciliation/preparation examples passed after
the fix (seed 38726). Reconciliation now preserves a deferral's status, reason
and execution eligibility, including when independent cleanup is needed.
The review's own dependency preparation failed and it ran no tests; it is not a
clean review or native acceptance evidence. The updated source can now be
published without changing a live review's head, with #5905 targeting main.

## Full CI follow-up

CI run 46243296096 on `b44d51351` completed its five shards: shards 3 and 4
passed; shards 0, 1 and 2 exposed five test failures. The failures identified a
database-free provisioning fixture missing the normal empty metadata field,
omitted authorization-parity scenarios for the two new tools, and a missing
build-job queue declaration. Each was reproduced locally before correction.

The fixture now supplies its metadata default, parity scenarios exercise
cross-tenant reads and member-level management denial, and preparation runs on
`low_priority` rather than occupying default control-plane threads. The three
focused slices passed 9, 7 and 28 examples respectively (seeds 43856, 13258 and
639). Lint passed; coherence retains its existing five reverse orphans and 116
unchecked gaps. System tests, agent-image checks and the other completed
workflow checks passed on the earlier head; a new head still needs fresh CI.

A read-only mapping refresh found no approved records for #5293/#5306/#5326/#5552.
Both named runtime assessments are stale. An initial comparison suggested
intent drift for #5293; the later canonical hash comparison below corrected that
finding. Neither draft can be approved while its assessment remains stale.
No mapping, assessment or retry history was mutated by the refresh.

## Resumed control-plane adoption

Published head `eae2b9924` passed all five CI shards and the aggregate in run
46245197995, plus the system, image and remaining workflow checks. After runtime
coordination, one normal `overmind restart jobs` replaced PID 1174021 with
2169820 at 15:53 UTC. The jobs readiness receipt, process heartbeat and a normal
post-boot queue completion were observed; web and both Temporal workers kept
their existing process identities. Development reloading remains disabled.
This establishes the new jobs boot, not successful native preparation.

The subsequent immutable-operator preflight still rejected preparation: Docker
sampling failed while a short-lived ordinary collector disappeared. Independent
inspection later confirmed its absence. Both feature flags remained off and no
operating build attempt was created.

A local correction excludes a failed sample only after independent inspection
proves the container stopped or disappeared. Final inventory still rejects new
containers and excluded containers that restart. Unknown or running containers
retain the conservative admission failure. The existing deadlines are unchanged.
Failing-first cases were reproduced; the corrected sampling, concurrency and
preparation slice passed 65 examples (seed 43978), with lint and coherence checks
passing. After capacity became available, the full capacity suite exposed five
unit tests inheriting the host's configured Docker backing-store probe. Isolating
that environment setting produced 154 passing examples (seed 28508). A healthy
live preflight remains pending. No native build,
artifact acceptance, selection enablement or source-issue closure is claimed.

## Live sampling and preparation follow-up

Published `4e625aacf` passed the immutable operator's live preflight at
17:40:52 UTC: fresh, nondegraded Docker evidence, normal admission allowed,
matching base image and architecture, and both flags off. Its hosted workflows
were queued at the latest read; the preceding head's green CI is not reused.

The first preparation controller denied CPU before confirmation. A subsequent
30-second resource check passed, but the confirmed public preparation call
deferred on the scheduler's admission lock at 17:45:03, before any build row or
container existed. Both flags were restored to off. The scheduler job completed
normally at 17:46:46; read-only observation confirmed the lock absent through
17:49:31. No lock was cleared or worker restarted to obtain admission.

The next controller passed CPU but denied memory before preparation at
17:52:34: minimum available memory was 6,293,856,256 bytes against the required
6,442,450,944. Its separate log is preserved. No operating execution attempt was
consumed; the earlier private failures remain spent.

Fresh GitHub and operating issue reads agree with the historical intent hashes
for #5293 and #5306. Both proposed criterion strings remain present, but both
canonical assessments are stale and neither source has an approved mapping.
The dated runtime proposal refresh preserves the original drafts and approves
nothing. Native acceptance, artifact publication, current-head SDK review,
effective worker adoption and real automatic source closure remain unverified.

The next confirmed request created operating receipt 1. Its inline job completed
at 17:57:28 with `deferred`, `attempt_consumed: false` and verified cleanup:
authoritative memory headroom prevented resource creation. Independent Docker
observation found no build container. Both flags returned to off.

The preparation response incorrectly retained the original `queued` snapshot
after that job had already persisted its deferral. A regression reproduced
expected `deferred` versus actual `queued`; reloading before return corrected
it. All 64 dependency-image service, model and tool examples passed (seed
58847). An earlier regression command included a nonexistent job-spec filename
and loaded no examples; it is retained as a failed invocation, not validation.
The operating receipt remains unspent and is not reset by this correction.

At 18:14 UTC, read-only registry resolution confirmed recipe 21 and the
`worker_adoption` version 7 implementation still match both historical mapping
proposals. The available root collector has the same implementation digest.
Both roles publish fresh heartbeats, but their boot deployment identities
differ from the current root deployment signal; a read-only collector call
returned `poll_revision_mismatch`. No measurement attempt or mapping was written.

The development deployment signal includes local source changes and untracked
files. The adoption/collection window must therefore preserve its exact source
snapshot; raw receipts can stay under the ignored `.git` evidence directory
until collection and its acceptance audit finish. Neither a fresh heartbeat nor
the shared Git HEAD alone proves adoption of the current dirty checkout.

## Stale reservation reconciliation

At 19:16 UTC, Temporal reported executions for runs 32541 and 32542 as failed,
closed at 18:43:40 and 18:42:43 respectively, with no pending activities. Paid
still marked both running and reserved 8 GiB for them. Neither had an actor
container. Run 32543 remained genuinely active and was left untouched.

At 19:24 UTC, a bounded scheduler admission window rechecked both execution
UUIDs, failed status and container absence, then used `AgentRun#fail!` to
reconcile their state. Execution identity and attempt metadata were preserved.
Normal callbacks were captured with public `GoodJob::Bulk` and dispatched
after releasing the scheduler lock. No workflow was cancelled or retried by
the reconciliation.

Build 1's reservation committed at 19:24:46 and the scheduler lock was released.
Its final capacity check deferred at 19:26:13 after the preceding callbacks ran.
The receipt remained unspent with cleanup verified; independent Docker
observation found no build container. Both flags were off at 19:26:25.
The next bounded admission handoff prioritizes the captured build job before
callbacks while retaining the same source, recipe, limits and capacity checks.

The priority admission window expired at 19:32:03 without another preparation
request. Its scheduler lock was released, both flags were off, and independent
Docker inventory was empty at 19:32:25. Run 32543 left the inflight cohort
normally; run 32754 remained reserved. The final physical sample was
6,071,287,808 bytes against 6,710,886,400 required. No actual build attempt was
consumed. Neither native acceptance nor artifact publication is claimed.

At 19:36:22, the existing project scheduler pause began a bounded drain for
project 19, with an independent restoration watchdog and a 19:50:37 deadline.
Active workflows continue; new queued runs wait. The global scheduler advisory
lock was released immediately after the project pause was set, preserving
other projects. The controller restores only its own pause reason on failure
or reservation commit; the watchdog provides a separate deadline restoration.
This is an operating coordination step, not native acceptance. Both pilot
flags remain off while waiting; build 1 retains its original unspent budget.

The first drain reservation committed at 19:38:10, but restoring scheduling
waited behind a PgHero scan transaction holding the project row. The scan
finished normally; scheduling resumed at 19:40:30. Final memory admission
deferred at 19:40:33 without resource creation. Its receipt remains preserved.

Within the original drain deadline, the next handoff dispatched the build
before restoring scheduling. An independent Docker watcher performed the
normal restore after confirming the native resource was running. Operating
build 1 actually started at 19:47:34 in container `6d41948834ea`, on base
`85a97f0ee379`, with Docker-confirmed 1 CPU, 2 GiB and 128 PIDs. The original
1,800-second build ceiling is unchanged. This actual attempt is now consumed
and must not be automatically retried. Scheduling was restored at 19:47:48;
the watcher exited 0. Preparation remains enabled for the running build and
selection remains off. Build success, cleanup, native tests and publication
are still unverified.

The isolated native-preflight observer now retries Docker `wait` observation
failures against the same container. A stubbed Docker regression first
reproduced premature cleanup after a transient wait error (exit 125), then
passed with one create, two waits and cleanup only after terminal observation.
Bash syntax passed. This checks operator observation behavior; it is not a
native acceptance run and does not change the running build or its ceiling.

Operating build 1 exhausted its approved 1,800-second ceiling. At 20:17:44
the controller reported failed with `Docker::Error::TimeoutError`, incomplete
dependency output and no accepted image. Setup and network isolation completed
with exit 0. Observations recorded a 2 GiB memory peak, repeated limit events
and no OOM kills. Removal was initially asynchronous; independent absence was
confirmed at 20:18:18. Normal reconciliation at 20:19:09 verified cleanup while
preserving failed status, consumed attempt, original limits, phase evidence and
start/completion timestamps. Active build reservations are zero; both flags
are off and project scheduling is restored. Native acceptance and publication
remain unrun.

A single fresh 45-minute / 3 GiB / 1 CPU / 128 PID attempt is proposed, not
authorized. It fits the observed configured per-execution ceilings but still
requires fresh normal admission. Neither the operating budget nor the spent
receipts were changed. The goal explicitly requires approval for a revised
budget; no further execution will begin before that decision.

The owner approved one fresh attempt at 45 minutes, 3 GiB, one CPU and 128
PIDs. The new envelope receives a new recipe identity; private build 4 and
operating build 1 remain spent with their original receipts and ceilings.
No new build has been admitted or executed at this point.

The revised envelope first reproduced the expected missing fresh identity
against the old profile. A separate mixed-budget regression reproduced a
6 GiB reservation for admitted 2+3 GiB receipts instead of 5 GiB. Accounting
now sums admitted receipt memory, with a configured fallback for missing or
invalid historical values. The dependency-image, model, tool and selected
DockerSnapshot/RunAdmission slice passed 158 examples (seed 58847) in the
private devcontainer test database. An earlier command named two nonexistent
spec files and executed zero examples; that invocation is not validation.

During revalidation, #5899 and #5905 were closed without merging and superseded
by #5914 at e21e5d20. Its Gemfile and lockfile differ from DCD, so the approved
fresh attempt must use the replacement current head and complete dependency
fingerprint. No native build, adoption or review of the replacement was
authorized merely by another session identifying it. The standing goal and
approved finite budget remain the authority for this pilot.
