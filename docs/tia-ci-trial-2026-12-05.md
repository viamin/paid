# TIA CI trial — 2026-12-05

## Decision

Enable conservative selective PR execution through the existing CI policy and
repository opt-in. The owner accepts manual handling of full-main CI failures
for this trial. Paid worker replacement and automatic recovery are separate work
under #5473; neither is claimed enabled by this decision. Tracking: #5474.

The first observed canary is #6052. Other eligible PRs use the same conservative
policy; this is a repository-wide opt-in, not a per-PR allowlist. Main pushes
retain the full RSpec suite, system tests and coverage gate. Required PR gates,
review rules and merge permissions remain unchanged. Paid continues to deny
automatic merge of selected-test proof while recovery is unavailable; the trial
does not remove that guard. Full-test fallbacks retain normal merge handling.

## Evidence and remaining measurements

- Full control/collection pairs at `b7f4936998edb89a9a5293fc119bd43d19f4fc9f`
  retained 2,452 spec files and 32,480 examples in each leg, with matching reporter
  identities and no application coverage loss. The same five pending examples
  occurred in both legs. Cold/warm ordering prevents a net-savings claim.
- The normal baseline for `48576724d95e5d3cd92e2a403a624a6cd28828f4`
  binds 2,459 complete, disjoint executed spec files and 32,665 passed examples.
  Full CI run 47441059641 and System run 47441059555 succeeded; publisher
  47445016199 produced artifact 15897844583. Pending counts were not extracted.
- The source-reader audit covers 3,083 application/library/support/factory
  inputs at that revision, digest
  `48c4c3227c5e3dd801f4e19f9e2a5c204394936dc9824e24cc7d7c700e7adffc`.
  Conservative inputs and existing always-run contracts still retain full scope.
  Incremental inspection through `0bf318bb4dd68cacbc48011b4ac617905b04bc36` covers 3083 inputs
  with digest `49309d5c27efb2368a0094451f44f3f26eda5ed6df0b09c6fd879da47d9e387a`; the five changed runtime files add no
  repository-file reader. No new whole-revision runtime tracing is claimed.
- The isolated two-workflow recovery rehearsal at
  `b9b0e08371d77e93a197bb4dd672c512f849565f` passed both cases. It used simulated
  GitHub and manually completed repair; it does not prove operating automatic
  recovery. The policy's `recovery_revision` references that rehearsal only.
- Historical fault campaigns observed no missed selected failures among 32
  injected faults. This is scoped evidence, not a universal miss-rate guarantee.

Actual selected PR execution, whole-workflow savings including collection and
planning overhead, and a live kill-switch fallback remain trial measurements.
The owner authorizes collecting those measurements after enablement rather than
requiring them as a prerequisite. No runtime transition is part of this trial.

The trial policy and parser passed 62 examples across six complete policy, baseline,
execution, workflow and collection spec files at seed 40147 in an isolated
network-disabled container. Reporter IDs matched the discovered inventory, with
zero failures, pending examples or errors outside examples. The parser fix first
reproduced two expected rejection failures among four policy examples, then
passed the complete six-file scope in 148 seconds. The initial policy-only run
passed 60 examples in 208 seconds; a prior 120-second QA timeout was rejected. This does not prove
ordinary selected PR execution or savings.

## Activation and observation

1. Merge the reviewed policy through normal PR checks. The policy changes the
   recipe, so retain the next successful full-main baseline before expecting
   selected execution. Missing or incompatible evidence falls back to full CI.
2. Set `PAID_TIA_SELECTIVE_ENABLED=true`; keep shadow collection enabled.
3. Run the ordinary #6052 PR workflow and retain its candidate-bound plan, shard
   reporter identities, final required gate and elapsed runner/artifact costs.
   A fallback is full verification, not successful selective acceptance.
4. Observe the next full main run and handle any failure manually. Automatic
   repair remains unavailable until #5473 is independently enabled and verified.

## Rollback

Set `PAID_TIA_SELECTIVE_ENABLED=false` to restore full PR execution without
changing main verification. Rerun any in-flight selected PR from its current
head when full verification is required. Retain the original run and evidence;
do not cancel another run or represent absent/skipped checks as verification.
