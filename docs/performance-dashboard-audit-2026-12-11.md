# Performance dashboard audit — 2026-12-11

## Evidence and limits

Inspected the local devcontainer's `/rails/performance/slow` and the
decision-metrics request trace. The page returned 500 requests above 500 ms,
with a configured seven-day window. This is a capped slow-request sample, not
all traffic or endpoint latency percentiles. Source baseline: `d3c2ec3a6`.

| Path | Sample count | Observed duration | Mean SQL time |
| --- | --- | --- | --- |
| Dashboard decision metrics | 2 | 87.8–96.2 s | 89.9 s |
| Dashboard eligibility breakdown | 2 | 57.8–98.2 s | 37.2 s |
| Inbox count | 2 | 20.3–52.4 s | 11.3 s |
| Dashboard metrics | 2 | 22.4–32.6 s | 25.8 s |
| Dashboard knowledge statistics | 2 | 23.1–25.2 s | 20.9 s |
| Dashboard performance | 2 | 16.0–26.7 s | 20.6 s |
| Dashboard queue preview | 38 | Mean 1.5 s | 0.24 s |

The GitHub proxy contributed 219 sampled requests averaging 2.0 s, but only
0.11 s of mean SQL time. Its total duration cannot be attributed to database
queries alone.

## Small fixes

- Reuse one aggregate grouped by goal and outcome for both performance
  summaries. Combine raw sums/counts before calculating averages and preserve
  missing-duration handling, existing filters and synthetic-run exclusion.
- Reuse one knowledge-usage aggregate grouped by artifact type and goal for
  type, goal and curated/derived summaries. Preserve explicit account filtering.

Each change removes one aggregate query per uncached service calculation.
Neither introduces a cache, background job, migration or dependency. The
performance refactor also removes duplicated summary arithmetic. Regression
tests assert exact totals and a single aggregate query; the original code
failed both query-budget assertions with two queries.

## Remaining investigation

The decision trace `f5aaf1e4a508b2252e1dd87af0631e0d` attributes 52.65 s to
the summary aggregate and roughly 33 s to six breakdown aggregates. A read-only
EXPLAIN under account 3 with tenant RLS enabled shows nested joins, a distinct
aggregate sort and repeated tenant-policy subplans. This identifies the query
shape; estimated costs do not prove which operator consumed the time.

The [bounded execution-plan investigation](performance/decision-metrics-investigation-2026-12-11.md)
now records actual plans, query-shape comparisons and same-snapshot result
checks. A narrower materialized decision input is a measured candidate for the
summary; it has not been wired into application code. Eligibility breakdown and Inbox count also need their own trace analysis.

These changes do not establish that the 90-second decision panel or every
dashboard timeout is fixed. No before/after operating-request latency or
production deployment is claimed; the devcontainer is the only operating
environment.

## Validation and simplicity review

In an isolated worktree/test database in the devcontainer, the two service spec
files passed 145 examples with zero failures. The two new regressions failed
on the original code specifically because each executed two aggregates. Lint
and LID structural checks passed; existing repository coherence advisories
remain. The test schema was prepared before the successful suite run.

Ponytail review traced the controller/service/cache/filter paths and reused
grouped results instead of introducing cache or query infrastructure. The
source changes remove 43 net lines. Final review preserves weighted averages,
empty buckets, missing durations, synthetic exclusion and account isolation.
