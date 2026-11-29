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
CONTAINER-RUNTIME-062 remains an operating gate.
