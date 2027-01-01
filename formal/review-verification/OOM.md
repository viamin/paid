# Review verification after a confirmed OOM

This experiment starts after the focused coding allowance is spent. It
models the final verifier failure and the scanner's decision for a single
captured head and set of trusted threads. It isolates [the retry policy](../../app/jobs/review_threads/retry_verification_job.rb)
from the [worker crash model](README.md). It covers provider failures and
inconclusive results. GitHub failures, timeouts and diff budgets have
separate retry rules.

An eligible plan means an unused verifier permitted by the current policy
and resources. A scope change retires the obligation. The model assumes
fair scanning, dispatch, verification, resolution and expiry of abandoned
claims. An Inbox item may wait indefinitely. No transition starts a coding run.

- `NoSilentStall` permits an Inbox pause. `AutomaticRecovery` requires
  an adjusted verification claim after a confirmed OOM if permission,
  scope, eligibility and remaining retry budget allow it.
- `ClaimProgress` checks the gap between the durable claim and dispatch.
  The worker can lose permission, eligibility or scope while collecting
  evidence. If the worker disappears, the scanner reports the abandoned
  claim after grace. Expiry abstracts the 15-minute timer.
- `OneAdjustment` charges the shared counter once per durable claim. A second
  OOM can claim the next unused eligible runner while attempts and candidates
  remain; exhaustion goes to the Inbox. Unknown failures and permanent failures
  cannot claim an adjustment.
- `SafeResolution` requires a current scope, permission and supporting
  evidence. The model abstracts evidence quality and host capacity.

## Results

Development container, 2026-12-31, experiment based on `302ffca2b0`.
TLC build `52a6ba2` on Temurin 21.0.13.1. The 32 initial states cover four
outcomes, two eligibility states and zero through three spent retries.

| Configuration | Distinct states | Result |
| --- | ---: | --- |
| OOMCurrent | 192 | Existing progress check passes |
| OOMStall | 192 | AutomaticRecovery fails, exit 13 |
| OOMAdjusted | 309 | All checks pass |

The counterexample starts with an eligible plan, zero attempts and a
confirmed OOM. Scan sends it to the Inbox. Poll repeats indefinitely with
the same head, permissions and zero attempts.

Run from this directory with the TLC jar path in `TLA2TOOLS_JAR`.

```sh
scratch=$(mktemp -d)
for config in OOMCurrent OOMStall OOMAdjusted; do
  java -cp "$TLA2TOOLS_JAR" tlc2.TLC -noGenerateSpecTE -metadir "$scratch/$config" \
    -config "$config.cfg" ReviewOOM.tla
done
```
