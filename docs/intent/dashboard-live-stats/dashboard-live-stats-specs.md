# Dashboard live statistics specifications

- [x] **DASHBOARD-LIVE-STATS-001** — The live counters SHALL preserve running,
  unclaimed-queued, completed-today, failed-today and active create-PR counts,
  including old running/queued rows and the existing completion-time predicates.
  *Code:* `Dashboard::LiveStats`.
  *Tests:* `spec/services/dashboard/live_stats_spec.rb`,
  `spec/services/dashboard/live_stats_input_scope_spec.rb`.

- [x] **DASHBOARD-LIVE-STATS-002** — On a cache miss, the aggregate SHALL exclude
  historical terminal rows before counter evaluation without adding a query.
  *Code:* `Dashboard::LiveStats`.
  *Tests:* `spec/services/dashboard/live_stats_input_scope_spec.rb`.

- [x] **DASHBOARD-LIVE-STATS-003** — Counts SHALL remain account-isolated,
  exclude synthetic operational runs except for queued checks and retain the account-keyed 20-second
  cache contract without mutating runs or queue authority.
  *Code:* `Dashboard::LiveStats`.
  *Tests:* `spec/services/dashboard/live_stats_spec.rb`.

- [x] **DASHBOARD-LIVE-STATS-004** — The Queued tile and its linked list SHALL
  include each unclaimed closeout verification and technical prerequisite
  validation alongside ordinary waiting runs. Claimed runs and preview
  provisioning SHALL stay out of both. Other counters SHALL exclude synthetic runs.
  The list SHALL identify the associated issue and preserve the waiting filter
  when sorting or narrowing the results.
  *Code:* `AgentRun.including_queued_checks`, `Dashboard::LiveStats`, `AgentRunsController#index`.
  *Tests:* `spec/services/dashboard/live_stats_spec.rb`, `spec/requests/dashboard_spec.rb`,
  `spec/services/dashboard/live_broadcaster_spec.rb`,
  `spec/helpers/application_helper_context_display_spec.rb`.
