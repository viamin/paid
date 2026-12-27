# Decision metrics query investigation — 2026-12-11

## Scope and method

Investigated `Analytics::OrchestrationDecisions::SummaryQuery` at application
revision `f5c2f9e0d4df496e170a02be74d26c59a256da92`, using the local devcontainer's
operating data. The original request trace attributed 52.65 seconds to this
summary within an 87.78-second panel request.

Plan measurements used read-only connections, account 3's tenant context,
tenant bypass disabled, JIT off, a one-second lock timeout and statement limits
of 15–45 seconds. Additional read-only result/isolation checks used statement
limits of 5–30 seconds, including deliberately mismatched/missing tenant context.
No indexes, policies, data, worker processes or application queries
were changed. Caches were not cleared. Timings vary with concurrent load and
cache warmth; these are bounded comparisons, not endpoint latency percentiles.

## Executed plans

The original query took 42.26 seconds on the initial probe. It processed
382,865 decision rows despite an estimate of about 69,000. Its nested joins
retrieved decision rows per project, then looked up linked runs. A distinct
aggregate sorted the joined input, retaining the JSON context through that
sort. Most time was below the sort, in row retrieval; this is not solely a
sorting problem or solely an agent-run join problem.

The original wrote 17,316 temporary blocks (about 135 MiB). Its largest sort
used about 60 MiB on disk. A count-only query took 0.77 seconds, and a status
breakdown took 3.70 seconds after that initial probe.

| Query shape | Executed plan time | Temporary blocks written |
| --- | --- | --- |
| Original, repeat before candidates | 12.77 s | 17,315 |
| Materialized narrow decision input, same summary/join | 5.06 s | 7,477 |
| Narrow input plus separately deduplicated run summary | 8.60 s | 7,152 |
| Original, repeat after candidates | 8.46 s | 17,316 |

The narrow input projects only agent-run ID, project ID, actor and extracted
decision status before joining runs and aggregating. Its plan chose a hash
join against visible runs, with a smaller sort (about 23 MiB) and about
58 MiB of temporary writes. It retains the distinct linked-run counts and
the original status definitions. The more complicated split-summary variant
offered no clear benefit and is not recommended.

## Same-snapshot equivalence

For each scope, the original and narrow candidate ran in one repeatable-read,
read-only transaction. Execution order alternated between scopes. All nine
summary values matched after the service's existing integer normalization.

| Scope | Decisions | Original | Narrow candidate | Results |
| --- | --- | --- | --- | --- |
| Cumulative | 382,866 | 14.251 s | 7.411 s | Equal |
| Last 24 hours | 4,849 | 0.018 s | 0.032 s | Equal |
| Last seven days | 49,824 | 0.561 s | 0.600 s | Equal |
| Project 19 | 222,804 | 3.044 s | 2.471 s | Equal |
| `select_agent` decisions | 56,673 | 2.179 s | 2.058 s | Equal |
| Empty project scope | 0 | 0.013 s | 0.009 s | Equal |

The cumulative result retained 34,321 distinct linked run IDs despite many
decisions referring to the same run. Tests with mismatched tenant context
(tenant 2 requesting known account 3 data) and missing tenant context returned
zero for every summary field in both versions. No system-access bypass was used.

## Recommendation and remaining work

There is enough evidence to implement a targeted narrow-input summary query.
The [SQL prototype](decision-summary-candidate-2026-12-11.sql) is a diagnostic
artifact, not application code. Its formatted, parameterized form was checked
against the measured candidate in a seven-day snapshot with 49,818 decisions;
all nine fields matched.

Implementation must construct that input from the existing filtered relation,
preserve parameter binding and tenant checks, and add regressions for duplicate
linked runs, default/unknown statuses, empty results, filters and isolation.
Keep the existing return shape and zero normalization. No new index, cache,
rollup framework, planner-setting override or permanent special case for one
filter is justified by these probes.

The benefit is concentrated in the large cumulative summary. Short-window
queries were already fast and did not improve. The other six report queries
remain separate historical scans; improving the summary alone does not prove
that the full decision-metrics panel is fast. Measure the integrated panel
after implementation before claiming its timeout problem resolved.

A later cumulative candidate rerun exceeded its 20-second statement budget.
The lower timings above are observed improvements, not a reliable upper bound
under operating load. Reducing repeated work across the whole report may still
be necessary; this candidate alone cannot guarantee a responsive panel.

Raw plans and probe receipts are retained locally under
`/tmp/paid-decision-*-actual.json`, `/tmp/paid-decision-equivalence-results.json`
and `/tmp/paid-decision-isolation-results.json`. No runtime implementation or
new application test run is claimed by this investigation.
