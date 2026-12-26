# EARS Specs: Account dashboard statistics

- [x] **DASHBOARD-STATS-001** — When both performance sections are requested,
  the system SHALL reuse one grouped run aggregate for outcome and goal
  summaries, preserve account/time/status/goal and synthetic-run filtering,
  and calculate outcome averages from raw sums and counts with missing
  durations excluded from the duration denominator.
  *Test:* `spec/services/dashboard/stats_spec.rb`.
