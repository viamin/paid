---
parent: PAID
prefix: DASHBOARD-STATS
---

# Account dashboard statistics

Mode: Full. Version: 1.3.0.

`Dashboard::Stats` reports historical run statistics for the requested account,
time range, status and goal. Its existing cache and synthetic-run exclusion stay
authoritative. Performance by goal and performance by outcome use one grouped
database aggregate per service instance. Outcome totals combine raw counts and
sums across goals before computing averages; they never average goal averages.
Missing durations do not contribute to the duration denominator.

Reusing the grouped result omits a duplicate historical scan without adding a
cache, background refresh, query framework or database migration. The existing
output shape, tenant filtering and filter semantics are preserved.
