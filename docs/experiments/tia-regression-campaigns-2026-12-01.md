# TIA regression campaigns, 2026-12-01

## Scope and decision

Three completed fault campaigns strengthen #5472's regression evidence. They do
not authorize selective CI. The [previous rollout decision](tia-shadow-rollout-decision-2026-11-30.md)
remains in force pending final source/recipe binding, a fresh trusted full-main
baseline, enabled recovery (#5473), and normal selective execution acceptance
(#5474). No TIA flags were enabled by these experiments.

The [verification receipt](tia-regression-campaigns-2026-12-01.json) records
per-shard counts, timing, artifact hashes, rejected/missing evidence, and limits.
Maps came from revision `a308589f45511a8276590870cf7f0cc43cfb4bf7`, collection
`46620747610:1`, recipe
`086e9f8fd9a0f2fe90c78cb68e2441ec1ae19745f8056d24175525231ec358ee`.
These experimental maps are not publication authority for the final main recipe.

## Results

| Fault | Full examples | Effective examples | Observed failures | Scope |
| --- | ---: | ---: | ---: | --- |
| Eligibility regression | 32,315 | 2,907 | 32 in both legs | 455 selected files |
| Historical StagePolicy query cache | 32,315 | 7,342 | 1 in both legs | 535 selected files |
| Historical service-name collision | 32,315 | 32,315 | 1 | Conservative full fallback |

All campaigns retained the five known pending examples and reported no outside
RSpec errors, missing shards, rejected evidence, or missed observed failing
examples. These are three faults, not 34 independent regressions. A successful
experimental workflow means its expected failure and evidence checks completed;
it does not mean the deliberately broken application passed.

The eligibility control passed both legs. Its
[control run](https://github.com/viamin/paid/actions/runs/46628417723) used
`d074869a1d63a61d44ad5250172a8b5d8e4463bc`; the
[injected run](https://github.com/viamin/paid/actions/runs/46631768048) used
`e3b37d6ab1f0c9f202c2fcb9f340831f5d61c025`.

The [StagePolicy replay](https://github.com/viamin/paid/actions/runs/46647911698)
used `44463036e24ae60e0329c4d9cec4f7f9ae0ca337` and reversed the final uncached
policy read fixed by `dba7fb637`. Both legs failed at
`./spec/services/ci/stage_policy_persistence_spec.rb[1:1]`.

The [collision replay](https://github.com/viamin/paid/actions/runs/46651217399)
used `bf52fa52599fe19ac83e014d99d8439d9aeb6bc6` and reversed runtime UUID naming
from `616f50e717`. It failed at
`./spec/services/containers/service_provisioner_spec.rb[1:2:3]`.
`constant_defining_ruby_input` required full scope: each shard executed one full
leg, with no separate selected leg. This verifies the fallback, not completeness
of the raw 14-file prediction.

Native installer HTTP 618 failures interrupted earlier attempts before some
shards ran. Completed campaigns use whole, internally consistent runs; results
from failed attempts were not pooled to fill missing shards. Historical final
runs used the existing bounded native installer retry without changing tool pins.

## Cost and limits

The paired experiments ran full first, then selected on the same hosted runner,
without resetting caches. Summed RSpec work was 4,594.13 versus 589.28 seconds
for the eligibility control (7.796×), 4,218.09 versus 533.14 seconds for its fault
(7.912×), and 3,713.64 versus 1,042.87 seconds for StagePolicy (3.561×).
These are single-observation runner-work ratios, not parallel workflow elapsed
time or net savings for ordinary PRs. Collision full fallback took 3,754.09
RSpec seconds and has no selected speedup comparison.

Collection/export added 20.395 seconds in one paired observation above a
4,057.17-second full control (about 0.50%); profile uploads totaled nine seconds
at GitHub's one-second timing resolution. The five exported maps contain
12,269,541 bytes. The earlier 230,588,664-byte figure describes all reported
profile artifacts, not map JSON alone.

A separate local ARM64 observation fetched 8,444,683 compressed profile bytes in
7.68 seconds overall; isolated planning took 7.14 seconds including Ruby/Bundler
and Docker RPC startup. These cross-environment observations cannot be added to
the hosted RSpec ratios to claim whole-PR savings.

The earlier historical planning sample still fell back on 10 of 11 changes.
Two historical fault replays do not replace that sample. Conservative document,
constant, static-input and always-run rules remain intact. Final rollout still
requires actual total CI costs, a reviewed benefit decision, recovery, and the
normal selective CI receipt and rollback checks.
