# Deep-graph validation audit: 2026-11-26

## Finding and change

The maximum-depth root-ranking example creates 500 issues and 499 dependency
edges through normal factories. Its 727.76-second result in the concurrent
integration diagnostic does not reproduce in isolation: the original passes
in 48.32 seconds, with 13.78 seconds creating issues and 28.84 seconds creating
edges. Ranking and remaining assertions take about 5.70 seconds.

Leaf-first construction already avoids walking a growing ancestor path, but
each edge still reloads the account-wide cycle graph. After acquiring the
existing account transaction lock, a distinct target with no outgoing
persisted declarations cannot lead back to its dependent. Return the existing
no-cycle result in that case. Self references and non-leaf targets retain the
full local and resolved-external graph check (DEPENDENCY-DECLARATIONS-008).
No factory callback, validation, tenant rule, graph-depth limit or assertion is
removed; the 500-node regression remains unchanged.

## Focused comparison

Base: `088588d223cbabf30e5d7eb1e93e7357f7e6c429`. All three runs use the same
workspace, example, seed 24680, coverage, FactoryProf, RSpecDissect and stage
timers, with fresh private PostgreSQL databases and normal tenant enforcement.
The repeated control loads the original cycle-check method from that revision.
Other Paid workloads remain active.

| Source | Example | Issue setup | Edge setup | Edge-setup SQL calls |
| --- | ---: | ---: | ---: | ---: |
| Original | 48.32 s | 13.78 s | 28.84 s | 4,491 |
| Leaf check | 43.21 s | 16.90 s | 20.12 s | 3,493 |
| Original control | 77.69 s | 33.58 s | 37.13 s | 4,491 |

Every run passes and retains all 500 issue and 499 edge factories. The change
removes 998 graph-query calls. Elapsed times vary, including unchanged issue
setup, so this sequence does not establish a general percentage speedup.
A separate copy of the retained full-run database passes in 96.83 seconds.
Its policies and tenant helper definitions match the fresh database; database
state and host contention remain separate investigation questions.

## Verification

The focused model, dependency parser, cycle and root-ranking files pass
177 examples with zero failures or pending. The new leaf-query regression
fails on the original implementation. Under an explicit tenant context, a
separate PostgreSQL session cannot acquire the writer's account lock.
The external-self-reference regression retains the exact cycle diagnostic.
Moving the lock below the shortcut makes the lock regression fail on an
unlocked competing session. Dropping the distinct-target condition makes the
external-self-reference regression fail. Both temporary mutations are outside
the repository; no unsafe variant is retained.

Feature-completion integration checks one preflight graph load, verifies real
cycle validation for each new edge, and confirms both persisted dependencies.
All 13 examples in that caller's spec pass (CONFIDENCE-DELIVERY-011).

A complete passing local comparison proving the requested 50% suite-runtime
reduction remains outstanding. No production deployment exists.

## Hosted recurrence: 2026-11-29

PR #5904 CI run `46246154746`, head
`fc2d157825fadd81fb3398d5598015883d0705ea`, passes all five shards. Its
maximum-depth example takes 1,880.17 seconds of shard 0's 2,639.39-second
RSpec run (6,212 examples, zero failures, five pending). Collection is disabled
on this pull-request run, so collector snapshots do not explain this result.
The downloaded shard artifact's SHA-256 is
`9e4644e788d90b7a8a2108bd8640ecf949074a725e43b2a06d3db7e68a7f626b`.

Two bounded devcontainer checks retain all 500 issue factories, 499 validated
edges, and both original assertions. They use source
`0219442e67e918bc55a421688a12ef7a2a43ce19`, whose ranking service, cycle
service, dependency model, ranking spec and schema match the hosted head.
The existing private database uses `paid_runtime`, with neither superuser nor
RLS bypass-role privileges. No schema reset or application worker restart occurs.

| Scope and seed | Issue setup | Edge setup | Ranking | Result |
| --- | ---: | ---: | ---: | --- |
| Maximum-depth example, 24680 | 19.04 s | 26.55 s | 1.08 s | 1 example, zero failures; 46.92 s total |
| Entire ranking file, hosted seed 17385 | 23.70 s | 21.46 s | 0.41 s | 26 examples, zero failures; 66.82 s total |

Both checks finish within their 180-second single-attempt bound. These stage
times diagnose the local runs, not the uninstrumented hosted outlier.

Paid subsequently rebases the PR onto main's manual-review identity fix:
head `eaa5389fd157a4ad3b476f15faa676528a37814f`, CI run `46250561026`.
All five shards and the coverage aggregate pass again. The same example now
takes 16.89 seconds; shard 0 reports 710.77 seconds with the same 6,212 examples,
zero failures and five pending. Its artifact SHA-256 is
`403043ce87829626fb50aed50978ca50fc150423b74af5254d198e593bb453bc`.
The rebase does not change this graph code or test. It is not evidence of a
graph-performance fix. The intermittent hosted slowdown remains unexplained;
neither bulk fixture insertion nor weakened graph coverage is justified by
these measurements.
