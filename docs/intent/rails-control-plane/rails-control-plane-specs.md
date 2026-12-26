# EARS Specs: Rails Control Plane

> Testable claims for the implemented Rails control plane. Status markers:
> `[x]` implemented · `[ ]` active gap · `[D]` deferred.
> Each ID is a grep target across specs, tests, and code (`grep -r RAILS-CONTROL-PLANE-001`).

## Request and Realtime Lifecycle

- [x] **RAILS-CONTROL-PLANE-010** — When Rails connects to the development
  PostgreSQL database, the connection SHALL disable JIT so interactive
  requests do not pay compilation cost for short eligibility queries; the
  production connection SHALL retain its default PostgreSQL JIT policy.
  *Tests:* `spec/config/active_record/database_configurations_spec.rb`.
  *Code:* `config/database.yml`.

- [x] **RAILS-CONTROL-PLANE-013** — When a non-production Rails boot provides
  `DATABASE_URL`, the development primary and test database configurations
  SHALL use that complete connection URL; development cable SHALL retain its
  dedicated database configuration without a generic URL mapping. Production
  SHALL retain `DATABASE_URL` while resolving its explicit primary/cache/cable
  configuration so the configured roles remain authoritative.
  *Tests:* `spec/paid/database_yml_erb_spec.rb`.
  *Code:* `config/database.yml`.

- [x] **RAILS-CONTROL-PLANE-009** — When Action Cable shuts down during a
  development code reload with a broadcast pending, the control plane SHALL
  complete shutdown without deadlocking, preserve the broadcast, and support
  broadcasts after restart.
  *Tests:* `spec/integration/action_cable/subscription_adapter/solid_cable_reload_spec.rb`.
  *Code:* `Gemfile`, `Gemfile.lock`, `lib/solid_cable/reload_safe_shutdown.rb`.

- [x] **RAILS-CONTROL-PLANE-001** — When an authenticated Rails request runs,
  the control plane SHALL apply tenant context for the current user's account
  before application code executes and SHALL clear tenant context again after
  the request completes, including when the request raises.
  *Tests:* `spec/controllers/application_controller_spec.rb`.
  *Code:* `ApplicationController#with_current_attributes`.

- [x] **RAILS-CONTROL-PLANE-002** — When an authenticated Rails request reaches
  the control plane, the system SHALL stamp an encrypted cable-auth cookie and
  Action Cable connections SHALL accept only subscribers that can be resolved
  from Warden or that encrypted cookie.
  *Tests:* `spec/channels/application_cable/connection_spec.rb`.
  *Code:* `ApplicationController#stamp_cable_auth_cookie`, `ApplicationCable::Connection`.

- [x] **RAILS-CONTROL-PLANE-006** — When an authenticated request belongs to a
  suspended or deactivated account, the control plane SHALL fail closed at the
  controller layer by allowing suspended accounts read-only access, rejecting
  suspended write attempts, and revoking deactivated account access across
  HTML, JSON, and SSE request paths.
  *Tests:* `spec/requests/tenant_enforcement_spec.rb`.
  *Code:* `TenantEnforcement`, `ApplicationController`.

## Background Work

- [x] **RAILS-CONTROL-PLANE-011** — When a resource profile refresh samples
  finished agent runs, it SHALL read only fields needed for the memory sample
  and use bounded database batches for every profile level, including metric
  limits for only the runs in the current batch.
  *Tests:* `spec/services/agent_run_resource_profiles/refresh_for_run_spec.rb`.
  *Code:* `AgentRunResourceProfiles::RefreshForRun#source_runs_for`,
  `AgentRunResourceProfiles::RefreshForRun#summarize_samples`.

- [x] **RAILS-CONTROL-PLANE-012** — When a finished run triggers a resource
  profile refresh, each GoodJob perform SHALL calculate one fallback level and
  enqueue the next level only after success, until all five levels are updated.
  *Tests:* `spec/jobs/agent_run_resource_profile_refresh_job_spec.rb`,
  `spec/services/agent_run_resource_profiles/refresh_for_run_spec.rb`.
  *Code:* `AgentRunResourceProfileRefreshJob`,
  `AgentRunResourceProfiles::RefreshForRun`.

- [x] **RAILS-CONTROL-PLANE-003** — The control plane SHALL use GoodJob as its
  lightweight Rails background executor with `async_server` as the default
  execution mode and a declared cron schedule for recurring maintenance and
  queue-processing work.
  *Tests:* `spec/config/good_job_configuration_spec.rb`.
  *Code:* `Paid::GoodJobConfig`, `config/initializers/good_job.rb`.

- [x] **RAILS-CONTROL-PLANE-024** — When the devcontainer serves isolated
  container credential bootstrap under bounded concurrent control-plane work,
  it SHALL run GoodJob in the existing external worker process and configure
  a default of five Puma request threads at web startup without requiring a
  devcontainer rebuild, honoring explicit thread-budget overrides, so two
  request slots remain at the default after three concurrent
  control-plane requests; credential selection, tenant identity, expiry, and
  finite client deadlines SHALL remain unchanged.
  *Tests:* `spec/lib/dev_script_spec.rb`.
  *Code:* `.devcontainer/devcontainer.json`, `Procfile.dev`, `bin/dev-web`, `bin/jobs`,
  `config/puma.rb`.

- [x] **RAILS-CONTROL-PLANE-030** — When the dedicated GoodJob worker is
  running, its readiness metadata SHALL distinguish boot readiness from a
  fresh GoodJob process heartbeat, scheduler availability, and bounded queue
  progress. An idle worker and a worker with only legitimately occupied
  scheduler threads SHALL remain healthy. If the worker loses process-record
  visibility, its heartbeat becomes stale, or runnable work waits beyond the
  configured progress window while a thread in that work's eligible scheduler
  pool is available, or the pool reports occupied threads without an active
  GoodJob execution owned by the process, the worker
  SHALL withdraw readiness and request the existing graceful GoodJob shutdown
  with the same forced-exit deadline as signal shutdown. A blocked shutdown
  SHALL not prevent the watchdog from exiting the process, and a subsequent
  signal SHALL force exit. A health observation during signal-driven draining
  SHALL NOT shorten that drain's existing deadline;
  it SHALL preserve active job ownership and SHALL not log job payloads or
  credentials.
  Queue eligibility SHALL honor GoodJob queue expressions, pauses, scheduling,
  and retained ownership. Progress in an unrelated pool SHALL not reset a
  stalled pool's window, and idle or occupied intervals SHALL not consume the
  next continuously waiting window. A GoodJob dispatch timestamp SHALL reset
  the eligible pool's progress window before that execution completes. An
  active owned execution SHALL keep a legitimately occupied pool healthy.
  *Tests:* `spec/lib/paid/good_job_worker_spec.rb`,
  `spec/lib/paid/good_job_worker_shutdown_spec.rb`,
  `spec/lib/paid/good_job_worker/health_snapshot_spec.rb`,
  `spec/lib/paid/worker_readiness_spec.rb`.
  *Code:* `lib/paid/good_job_worker.rb`, `lib/paid/worker_readiness.rb`,
  `lib/paid/good_job_worker/health_snapshot.rb`, `bin/jobs`.

- [x] **RAILS-CONTROL-PLANE-014** — When the development web process exits 137,
  its wrapper SHALL restart it with bounded backoff without stopping the
  Temporal workers. Other exit codes and repeated exit 137 SHALL surface as
  failures.
  *Tests:* `spec/lib/dev_script_spec.rb`.
  *Code:* `Procfile.dev`, `bin/dev-web`.

- [x] **RAILS-CONTROL-PLANE-015** — While the development supervisor monitors
  Overmind, it SHALL periodically record Puma RSS, Temporal worker RSS, host
  available memory, workspace cgroup usage and limit, and the OOM kill counter
  without starting another long-running process.
  *Tests:* `spec/lib/dev_script_spec.rb`.
  *Code:* `bin/lib/dev_supervisor.sh`.

- [x] **RAILS-CONTROL-PLANE-016** — When a tmux socket is at least one minute old
  and its server has no sessions, development startup SHALL stop that server
  and remove its socket. It SHALL preserve newer sockets while their first
session may be starting. Startup SHALL serialize same-workspace socket cleanup
with Overmind launch so an inspected socket cannot be replaced before it is
stopped. Supervisor health checks SHALL ignore empty servers rather than
restart a healthy Overmind session, while still detecting dead panes and
failures when no tmux socket responds.
  *Tests:* `spec/lib/dev_script_spec.rb`.
  *Code:* `bin/lib/dev_supervisor.sh`.

- [x] **RAILS-CONTROL-PLANE-017** — When the Overmind control socket is absent
  but an Overmind tmux session exists for this workspace, or another
  same-workspace startup holds the cleanup-and-launch lock,
  development startup SHALL promptly refuse to launch duplicate services and
  explain how to inspect the existing session.
  *Tests:* `spec/lib/dev_script_spec.rb`.
  *Code:* `bin/dev`, `bin/lib/dev_supervisor.sh`.

- [x] **RAILS-CONTROL-PLANE-019** — When a full `bin/dev-update` finds no
  Overmind control socket but finds a live Overmind tmux pane rooted at its
  workspace, it SHALL stop only that socket/session before setup and replacement
  startup. It SHALL not stop another worktree's session or act when no matching
  session exists. If tmux explicitly reports no server running at a socket
  or that its path no longer exists,
  it SHALL continue setup and replacement startup without attempting to stop
  a session at that socket. If inspection otherwise fails or stopping fails, it SHALL fail before setup
  with the socket/session identity and a diagnostic snapshot.
  *Tests:* `spec/lib/dev_update_spec.rb`.
  *Code:* `bin/dev-update`, `bin/lib/dev_supervisor.sh`.

- [x] **RAILS-CONTROL-PLANE-018** — When a developer starts Paid with
  `bin/dev`, the development web process SHALL expose PgHero at `/pghero` without
  authentication by default for requests to the PostgreSQL
  database configured through `DATABASE_URL`. PgHero's gem and route SHALL be
  absent from non-development environments, and the integration SHALL not
  require another service or database. The system-test environment SHALL NOT
  mount the PgHero route. Native development SHALL bind the web
  server to loopback; Docker Compose SHALL publish the web port only to host
  loopback while allowing the published request to reach PgHero. Requests from
  Tailscale reaching `docker-compose.yml`'s published port SHALL NOT load the
  PgHero dashboard. A configured `PGHERO_PASSWORD` SHALL enable HTTP Basic
  authentication. The
  `.devcontainer` VS Code environment already forwards its web port for direct
  Tailscale reachability of the whole app, predating PgHero; that forwarding
  SHALL continue, so PgHero SHALL be accessible without credentials to anyone
  who can reach that forwarded development web port, including restricted agent
  containers that can reach the Compose proxy. PgHero SHALL reject non-GET
  requests, hide query termination and Explain controls, and normalize displayed
  query text to filter literal values. Development PostgreSQL SHALL
  preload `pg_stat_statements`, and a newly initialized development primary
  database SHALL install the extension so PgHero shows current query stats and
  slow queries without requiring historical query capture. `bin/setup` SHALL
  also install the extension on existing Compose development databases. The development
  dashboard SHALL flag queries averaging at least 100 ms after five calls.
  *Tests:* `spec/config/pg_hero_development_integration_spec.rb`,
  `spec/requests/pghero_development_spec.rb`, `spec/lib/setup_script_spec.rb`.
  *Code:* `Gemfile`, `config/routes.rb`, `config/routes/pghero_development_routes.rb`,
  `config/pghero.yml`, `bin/dev-web`, `bin/setup`, `docker-compose.yml`,
  `.devcontainer/compose.yaml`, `docker/postgres/init-multiple-dbs.sh`.

- [x] **RAILS-CONTROL-PLANE-020** — While Rails runs in development with
  PgHero history tables migrated, GoodJob SHALL schedule query-statistics capture
  every minute for the configured primary database and SHALL prevent concurrent
  captures and cleanup across application processes using the same database
  advisory lock. Each capture SHALL use PgHero's
  supported top-100-by-combined-planning-and-execution-time interval capture, resetting current
  counters for that database and persisting normalized query text, call counts,
  combined planning/execution totals, and capture time in the existing primary database. Previously
  committed samples SHALL remain available after database recovery. Stored query
  text SHALL filter literal values, including those in utility statements, and
  remove SQL comments without corrupting multibyte query text.
  Non-development environments SHALL NOT schedule or execute PgHero collection
  or require its development-only gem at job execution. Development setup SHALL
  provision an administrator-owned, no-argument reset helper scoped to the
  connected database with a fixed safe search path and public execution revoked.
  Only the configured application role SHALL receive helper execution; that
  role SHALL remain non-superuser without general statistics-reset authority.
  Reprovisioning SHALL restore administrator ownership and revoke former
  application roles' helper execution grants.
  *Tests:* `spec/jobs/pg_hero_capture_query_stats_job_spec.rb`,
  `spec/services/development/pg_hero_history_spec.rb`,
  `spec/config/pg_hero_development_integration_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Development database investigation history.

- [x] **RAILS-CONTROL-PLANE-021** — While Rails runs in development,
  GoodJob SHALL schedule daily PgHero table/index size capture and cleanup of
  query and space samples older than 14 days in the configured primary database.
  Cleanup SHALL remove query-text records without retained samples, SHALL NOT
  remove query text referenced by retained samples, and SHALL NOT delete
  application business records. Diagnostic tables SHALL be installed by normal
  Rails migrations and SHALL NOT require another database or service.
  *Tests:* `spec/jobs/pg_hero_capture_space_stats_job_spec.rb`,
  `spec/services/development/pg_hero_history_spec.rb`,
  `spec/jobs/pg_hero_clean_history_job_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Development database investigation history.

- [x] **RAILS-CONTROL-PLANE-022** — If development PgHero capture fails
  because its tables are missing, PostgreSQL is recovering, permissions are
  insufficient, or persistence fails, the job SHALL report failure through
  GoodJob rather than a successful empty capture and SHALL NOT retry in an
  immediate unbounded loop. Query capture, space capture, and cleanup jobs SHALL
  use the ApplicationJob perform timeout with a 30-second ceiling. Missing
  history tables SHALL NOT prevent application
  boot. Diagnostics documentation SHALL identify the loss of unsampled or
  interrupted work and the possible loss of an interval between PgHero's
  non-atomic reset and insertion. Background collection SHALL preserve the
  dashboard's read-only HTTP boundary and normalization requirements in
  RAILS-CONTROL-PLANE-018.
  *Tests:* `spec/jobs/pg_hero_capture_query_stats_job_spec.rb`,
  `spec/services/development/pg_hero_history_spec.rb`,
  `spec/requests/pghero_development_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Development database investigation history.

- [x] **RAILS-CONTROL-PLANE-023** — When development PostgreSQL query
  diagnostics are provisioned through either supported Compose configuration
  or setup of an existing supported local server, the system SHALL enable
  `pg_stat_statements.track_planning` by default and SHALL provide a documented
  operator opt-out independent of query and space history. Provisioning SHALL
  NOT change production PostgreSQL configuration, including when production
  is selected through `RACK_ENV` without `RAILS_ENV`. Documentation SHALL describe
  planning-tracking overhead, how to inspect planning counters through SQL,
  their reset on query capture or database recovery, and their inclusion in
  PgHero 4.1's combined totals without separate planning counters in its display
  or stored history. Documentation SHALL distinguish these
  diagnostics from peak process memory measurements and OOM attribution.
  *Tests:* `spec/config/pg_hero_development_integration_spec.rb`,
  `spec/lib/setup_script_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Development database investigation history.

- [x] **RAILS-CONTROL-PLANE-025** — While Rails runs in development, the
  overview scanner SHALL inventory every addressable finding category the
  installed PgHero Overview renders — slow queries, suggested, duplicate,
  invalid, and unused indexes, invalid constraints, long-running queries,
  connection pressure, idle-in-transaction connections, cache hit rate,
  sequence danger, unreadable sequences, transaction ID danger, inactive
  replication slots, and query-stat availability — by calling PgHero's Ruby
  methods with the Overview's thresholds, and SHALL apply the documented
  policy that classifies each category as actionable, persistence-gated, or
  an informational exclusion with a recorded reason. Non-development
  environments SHALL NOT schedule or execute the scan or require the
  development-only PgHero gem.
  *Tests:* `spec/services/development/pg_hero_overview/collect_spec.rb`,
  `spec/services/development/pg_hero_overview/policy_spec.rb`,
  `spec/jobs/pg_hero_overview_scan_job_spec.rb`,
  `spec/config/pg_hero_development_integration_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Development PgHero Overview
  finding issues.

- [x] **RAILS-CONTROL-PLANE-026** — While Rails runs in development,
  GoodJob SHALL schedule the PgHero overview scan hourly on the maintenance
  queue with concurrency limited to one perform, and a manual rake
  invocation SHALL run the same collector, policy, state, and issue-filing
  path as the scheduled job. The shared scan path SHALL serialize each target
  project's collection, GitHub lookup, and issue filing independently of
  GoodJob so `perform_now` and scheduled executions cannot create duplicate
  issues for a finding.
  *Tests:* `spec/config/pg_hero_development_integration_spec.rb`,
  `spec/jobs/pg_hero_overview_scan_job_spec.rb`,
  `spec/services/development/pg_hero_overview/scan_spec.rb`,
  `spec/services/development/pg_hero_overview/scan_concurrency_spec.rb`,
  `spec/lib/tasks/development_pghero_rake_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Repair assessment and ownership.
  *Design:* `rails-control-plane-design.md`, Development PgHero Overview
  finding issues.

- [x] **RAILS-CONTROL-PLANE-027** — The development overview scanner SHALL
  retain stable project/database/finding identities while publishing one issue
  per assessed repair with explicit member identities and evidence. Recovery
  SHALL adopt marked open or closed work even when observation rows already
  exist, preserve established ownership, and never duplicate an ambiguous write.
  Adopting closed work SHALL NOT itself reopen it: recurrence may reopen only
  a persisted scanner-owned closure, preserving manual or external closure.
  Embedded query text SHALL be literal-filtered and contain no credentials.
  *Tests:* `spec/services/development/pg_hero_overview/issue_filer_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Repair assessment and ownership.

- [x] **RAILS-CONTROL-PLANE-028** — When the development PgHero overview
  scan observes a transient category — long-running queries (excluding
  autovacuum workers), connection pressure, idle-in-transaction connections,
  or a below-threshold cache hit rate — it SHALL file an issue only after
  the finding persists across consecutive scans, using persisted observation
  state that survives restarts. Continuity and stale-gap decisions SHALL use the
  same scan clock. Cumulative `pg_stat_statements` totals and
  counter resets SHALL be judged through PgHero's windowed aggregation
  rather than raw lifetime counters. The scan SHALL cap new issues per run
  and defer excess findings — without dropping them — to the next scan.
  *Tests:* `spec/services/development/pg_hero_overview/scan_spec.rb`,
  `spec/services/development/pg_hero_overview/state_store_spec.rb`,
  `spec/services/development/pg_hero_overview/issue_filer_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Development PgHero Overview
  finding issues.

- [x] **RAILS-CONTROL-PLANE-029** — When a development PgHero overview scan
  cannot observe a category because query stats are unavailable or a
  collection query times out, or when a collector database error, GitHub
  lookup, or GitHub write fails, the scan SHALL surface a failed or
  explicitly incomplete result rather than an apparent all-clear, SHALL NOT
  close issues for categories it could not observe, and SHALL NOT create
  duplicate issues when the GitHub lookup fails.
  *Tests:* `spec/services/development/pg_hero_overview/collect_spec.rb`,
  `spec/services/development/pg_hero_overview/scan_spec.rb`,
  `spec/services/development/pg_hero_overview/issue_filer_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Development PgHero Overview
  finding issues.

- [x] **RAILS-CONTROL-PLANE-043** — When a collected PgHero slow-query warning
  becomes absent, the scanner SHALL keep its managed repair open until it records
  two fresh below-threshold samples for the same query hash, each meeting the
  configured call minimum and separated by at least the 45-minute slow-query
  confirmation window, which sits below the hourly scan cadence so cron drift
  between consecutive runs cannot drop a confirmation. A retained reread,
  low call count, no traffic, history expiry, missing query shape, telemetry or
  counter reset, unavailable category, or incomplete collection SHALL NOT count
  as recovery evidence. The scanner SHALL require the same confirmation-window
  spacing and call-count-advancing evidence before reopening a scanner-recorded
  managed slow-query repair, and SHALL retain manually or externally closed work
  unchanged. A
  query-shape replacement SHALL require explicit representative-execution or
  acceptance evidence: a repair plan SHALL record its declared acceptance
  requirement, a pending requirement SHALL keep the managed owner open with the
  outstanding requirement visible in its issue body, and acceptance SHALL be
  recorded only through the explicit manual entry point, never inferred from
  issue state. The scanner SHALL close a shared repair only when all members meet
  their resolution evidence and recorded explicit acceptance requirements; its
  closure write SHALL refresh generated member status and evidence while
  preserving authored text and ownership markers. If that remote close succeeds
  but its local checkpoint fails, a retry SHALL recover scanner-closure ownership
  from the repair-bound marker written with the close, without claiming external
  closures that lack that marker. It SHALL recover before branching on current
  activity, including immediate recurrence, and SHALL retain the first fresh
  recurrence sample through the existing two-confirmation gate without letting
  publication-only retries manufacture confirmations.
  A failed local reopen checkpoint SHALL NOT authorize reopening a subsequently
  closed issue whose remote body no longer carries the matching closure marker.
  *Tests:* `spec/services/development/pg_hero_overview/issue_filer_spec.rb`,
  `spec/services/development/pg_hero_overview/plan_repairs_spec.rb`,
  `spec/lib/tasks/development_pghero_rake_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Repair assessment and ownership.

- [x] **RAILS-CONTROL-PLANE-007** — When multiple hosts run the GoodJob cron
  scheduler, the system SHALL prevent duplicate scheduled jobs by stamping
  every cron enqueue with a `(cron_key, cron_at)` pair guarded by the unique
  index `index_good_jobs_on_cron_key_and_cron_at_cond`, so a second host firing
  the same tick enqueues nothing.
  *Tests:* `spec/config/good_job_cron_dedup_spec.rb`.
  *Code:* `config/initializers/good_job.rb`, `db/schema.rb`.

## Current View Stack

- [x] **RAILS-CONTROL-PLANE-004** — The control plane SHALL continue to ship
  ERB and Turbo-stream templates as the active view stack until a dedicated
  component-layer migration replaces them.
  *Code:* `app/views/projects/agent_runs/show.html.erb`, `app/views/projects/knowledge_recommendations/update.turbo_stream.erb`.

- [x] **RAILS-CONTROL-PLANE-008** — While the project show page renders its
  header — project name, status badge, action buttons, and external tracker
  link pills — the control plane SHALL keep the page inside the viewport width
  on mobile-size screens: the header containers SHALL wrap, and long project
  names and long external link URLs SHALL break within their flex containers
  rather than widening the document horizontally.
  *Tests:* `spec/system/projects/mobile_header_layout_spec.rb`.
  *Code:* `app/views/projects/show.html.erb` (project header).

- [D] **RAILS-CONTROL-PLANE-005** — When a Phlex migration is approved, the
  control plane SHALL update this segment to replace the ERB-specific claim with
  the new shipped component-layer behavior.

- [x] **RAILS-CONTROL-PLANE-031** — When a development Temporal worker exits
  139, its wrapper SHALL retry at most three times within five minutes with
  increasing delay and retain role-specific Ruby crash reports. Other exits
  SHALL surface unchanged. INT or TERM SHALL stop the child without recovery,
  including during boot and restart backoff. If the crash-report directory
  cannot be secured, the wrapper SHALL fail before launching a worker.
  *Tests:* `spec/lib/dev_temporal_worker_spec.rb`.
  *Code:* `bin/dev-temporal-worker`, `Procfile.dev`.

- [x] **RAILS-CONTROL-PLANE-032** — When GoodJob receives INT or TERM, its
  signal handler SHALL dispatch graceful shutdown outside trap context. A
  subsequent signal SHALL force exit, and the graceful path SHALL retain its
  shutdown watchdog and readiness withdrawal.
  *Tests:* `spec/lib/paid/good_job_worker_spec.rb`.
  *Code:* `lib/paid/good_job_worker.rb`, `bin/jobs`.

- [x] **RAILS-CONTROL-PLANE-041** — In development, a degraded GoodJob
  observation SHALL withdraw readiness immediately, and SHALL request graceful
  recovery only after degradation persists across fresh observations for thirty
  seconds. A healthy observation before recovery SHALL reset confirmation and
  restore readiness with its original boot revision; draining SHALL NOT restore
  readiness. Recovery SHALL retain GoodJob's existing drain deadline and
  job-ownership rules. Development SHALL
  restart only the exited GoodJob child, with increasing backoff and at most
  three restarts within five minutes. Exhaustion SHALL leave GoodJob stopped and
  unready while web and Temporal services remain running. Operator shutdown
  SHALL stop the wrapper and child without restarting, including during backoff.
  Supervisor process-group signals SHALL request only one graceful child drain.
  The wrapper SHALL bound its wait beyond the child's forced-exit deadline and
  reap the child before exiting; the supervisor's stop timeout SHALL cover that
  bound. Shutdown during capsule startup SHALL NOT publish readiness afterward.
  *Tests:* `spec/lib/dev_good_job_worker_spec.rb`,
  `spec/lib/paid/good_job_worker_spec.rb`, `spec/lib/dev_script_spec.rb`,
  `spec/lib/paid/good_job_worker_shutdown_spec.rb`,
  `spec/lib/paid/worker_readiness_spec.rb`.
  *Code:* `bin/dev-good-job-worker`, `bin/dev`, `Procfile.dev`, `bin/jobs`,
  `Paid::GoodJobWorker::RecoveryCoordinator`, `Paid::WorkerReadiness.mark_ready!`.

- [x] **RAILS-CONTROL-PLANE-042** — In development, the dedicated GoodJob
  entrypoint SHALL boot with application constant reloading disabled and eager
  loading enabled, so background threads retain stable job and model classes.
  The web process SHALL retain development reloading. Development file logging
  SHALL rotate at twenty MiB using Rails' bounded backup policy. Recovery SHALL
  preserve GoodJob ownership and restart only the jobs role.
  *Tests:* `spec/config/development_good_job_boot_spec.rb`.
  *Code:* `bin/jobs`, `config/environments/development.rb`.

- [x] **RAILS-CONTROL-PLANE-033** — Before creating repair issues, the development
  overview scanner SHALL assess current observations and trusted existing work
  through bounded `Llm::Request`/`agent_harness` inference, validate an explicit
  partition into repair coverage or reasoned deferrals and same-project owners,
  and defer publication on malformed, incomplete, unavailable, or oversized
  evidence. No failure SHALL fall back to per-observation issue creation.
  *Tests:* `spec/services/development/pg_hero_overview/plan_repairs_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Repair assessment and ownership.

- [x] **RAILS-CONTROL-PLANE-034** — The scanner SHALL persist repair membership,
  retain one canonical owner across recurrence and trusted supersession, and
  close managed repair issues only when every member is no longer observed in
  successfully collected categories. Shared evidence SHALL be rendered together;
  consolidation SHALL retain each source repair's instructions and rationale
  without appending them again on repeated imports or assessments. Attaching new
  findings to an existing repair SHALL retain the assessment's instructions and
  rationale alongside the existing requirements;
  externally managed issues and PRs SHALL NOT be rewritten, reopened, or closed.
  *Tests:* `spec/services/development/pg_hero_overview/issue_filer_sync_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Repair assessment and ownership.

- [x] **RAILS-CONTROL-PLANE-035** — Development preview SHALL execute the same
  collection, assessment and planning path with no GitHub writes and no committed
  observation or repair changes, and expose proposed work and incomplete coverage.
  *Tests:* `spec/services/development/pg_hero_overview/scan_spec.rb`,
  `spec/lib/tasks/development_pghero_rake_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Repair assessment and ownership.

- [x] **RAILS-CONTROL-PLANE-036** — Successful detailed assessments SHALL persist
  their timestamp, observation fingerprint, disposition and reason. Bounded
  selection SHALL include a never-assessed observation when one exists and the
  least recently assessed pending observation when one exists, while permitting
  AI-selected related findings. Incoming observations SHALL NOT indefinitely
  postpone reassessment of older deferrals. Extra selection metadata SHALL NOT
  affect selected evidence or publication; required fields, known identities and
  response bounds SHALL remain validated. Unselected findings, failed assessments and previews SHALL NOT be
  recorded as completed detailed assessments.
  *Tests:* `spec/services/development/pg_hero_overview/plan_repairs_spec.rb`,
  `spec/services/development/pg_hero_overview/issue_filer_sync_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Repair assessment and ownership.

- [x] **RAILS-CONTROL-PLANE-037** — The scanner SHALL publish only proposals with
  affirmative publication readiness, supporting evidence and no missing evidence.
  Conditional proposals SHALL become reasoned deferrals. Assessment SHALL seek
  a safe repair to the underlying concern; zero recorded scans alone SHALL NOT
  establish index-removal readiness. Duplicate-index evidence SHALL include the
  actual candidate and covering index definitions, validity and uniqueness.
  *Tests:* `spec/services/development/pg_hero_overview/plan_repairs_spec.rb`.
  *Design:* `rails-control-plane-design.md`, Repair assessment and ownership.

- [x] **RAILS-CONTROL-PLANE-038** — Slow-query assessment evidence SHALL retain
  literal-redacted SQL up to 16,000 bytes, preserving complete predicates and
  ordering when they fit. Evidence SHALL explicitly mark truncation beyond that
  bound without changing finding identity. Redaction failure SHALL NOT expose
  raw SQL. Other query categories SHALL retain their existing text bounds and
  identities. Existing assessment input and publication budgets SHALL remain bounded.
  *Tests:* `spec/services/development/pg_hero_overview/collect_spec.rb`.
  *Code:* `Development::PgHeroOverview::Collect`.
  *Design:* `rails-control-plane-design.md`, Repair assessment and ownership.

- [x] **RAILS-CONTROL-PLANE-039** — Scan exclusion SHALL use a project-specific
  PostgreSQL advisory lock without requesting an exclusive project row lock across
  collection, GitHub calls or inference. Same-project entry points SHALL remain serialized;
  other projects and updates to non-key project fields SHALL proceed independently.
  Failure SHALL release scan exclusion. Dirty-record rejection and preview rollback SHALL
  be preserved.
  *Tests:* `spec/services/development/pg_hero_overview/scan_concurrency_spec.rb`,
  `spec/services/development/pg_hero_overview/scan_spec.rb`.
  *Code:* `Development::PgHeroOverview::Scan`.
  *Design:* `rails-control-plane-design.md`, Scheduling and concurrency.

- [x] **RAILS-CONTROL-PLANE-042** — Between repairs, PgHero publication SHALL stop at 25
  repair changes or its elapsed-time budget and report unfinished work. Completed
  observation and repair checkpoints SHALL survive a later publication failure.
  For projects already started, a bounded, coalesced continuation SHALL publish
  existing repair owners from persisted evidence without collection, inference, new issue creation, or
  advancing persistence counters. Trust, category-coverage safety, per-project
  scan exclusion and dry-run rollback SHALL remain enforced. Exhausted
  continuation limits SHALL surface a failure rather than a clean scan.
  Retries SHALL retain per-project progress: completed projects SHALL NOT be
  recollected, interrupted publication SHALL resume, and unvisited projects
  SHALL still collect. An interrupted advisory-lock acquisition SHALL discard
  its connection so an uncertain lock cannot return to the pool.
  Publication-only completion SHALL NOT claim fresh clean collection.
  *Tests:* `spec/services/development/pg_hero_overview/scan_concurrency_spec.rb`,
  `spec/services/development/pg_hero_overview/scan_spec.rb`,
  `spec/services/development/pg_hero_overview/issue_filer_spec.rb`,
  `spec/jobs/pg_hero_overview_scan_job_spec.rb`.
  *Code:* `Development::PgHeroOverview::Scan`,
  `Development::PgHeroOverview::IssueFiler`, `PgHeroOverviewScanJob`.

- [x] **RAILS-CONTROL-PLANE-040** — Duplicate- and unused-index assessment SHALL receive
  definitions, validity and uniqueness for every catalog index on the same schema
  and table, including partial or invalid alternatives as untrusted evidence.
  Unused-index evidence SHALL distinguish an unavailable catalog from an empty
  catalog without another catalog read.
  With unchanged chosen-pair evidence, catalog context order SHALL NOT change
  finding identity or fingerprint. Code SHALL NOT
  select alternate coverers or group repairs by table names; AI SHALL assess
  their actual definitions and shared repair scope within existing input budgets.
  *Tests:* `spec/services/development/pg_hero_overview/collect_spec.rb`,
  `spec/services/development/pg_hero_overview/plan_repairs_spec.rb`.
  *Code:* `Development::PgHeroOverview::Collect`,
  `Development::PgHeroOverview::PlanRepairs`.
  *Design:* `rails-control-plane-design.md`, Repair assessment and ownership.

- [x] **RAILS-CONTROL-PLANE-044** — Queued agent dispatch SHALL retain native
  priority ahead of ordinary priority-0 jobs in its latency pool.
  Deferred human-feedback collection SHALL use the hourly pool,
  including delayed sweep children. Routing SHALL NOT bypass dispatcher
  admission, singleton, locking or bounded-loop controls.
  Persisted-job corrections SHALL be limited to unperformed, unlocked work and
  preserve identity, arguments, attempts and schedule; changing class defaults
  alone SHALL NOT be claimed as adoption of already queued work.
  *Tests:* `spec/config/application_job_queue_priority_spec.rb`,
  `spec/jobs/delayed_human_feedback_collection_job_spec.rb`,
  `spec/jobs/process_run_queue_job_priority_spec.rb`.
  *Code:* `ProcessRunQueueJob`, `HumanFeedbackCollectionJob`.

- [x] **RAILS-CONTROL-PLANE-045** — Every concrete application job, including
  namespaced and inherited jobs, SHALL have a reviewed assignment to the
  five-second, thirty-second, five-minute, hourly or isolated shadow-evaluation
  pool. Chat turns, confirmations, requested chat provisioning and live
  broadcasts SHALL use the five-second pool; dispatch and cancellation SHALL
  use the thirty-second pool; resource-profile calculation and historical
  feedback SHALL use the hourly pool.
  *Tests:* `spec/config/application_job_queue_priority_spec.rb`.
  *Code:* `ApplicationJob`, application job queue declarations.

- [x] **RAILS-CONTROL-PLANE-046** — GoodJob SHALL default to seven execution
  threads across isolated latency pools allocated 1/2/2/1/1 in increasing target
  order, with shadow evaluation last. Legacy allocation names SHALL normalize
  before budget reconciliation; a multi-thread legacy default pool SHALL donate
  one slot to interactive work unless interactive capacity is explicitly set.
  Every pool SHALL retain one protected slot;
  slower pools SHALL relinquish surplus threads first. An allocation that
  cannot fit its configured ceiling SHALL fail explicitly. Validated queue
  names SHALL permit numeric latency targets. A held hourly control execution
  SHALL NOT prevent completion, interactive, served legacy default or
  maintenance, or shadow work from starting in its own configured pool.
  *Tests:* `spec/services/worker_settings/good_job_queues_spec.rb`,
  `spec/config/good_job_configuration_spec.rb`,
  `spec/system/good_job_queue_isolation_spec.rb`.
  *Code:* `WorkerSettings::GoodJobQueues`, `Paid::GoodJobConfig`, `TenantSetting`.

- [x] **RAILS-CONTROL-PLANE-047** — Legacy queued-delivery migration SHALL take
  GoodJob's native execution advisory lock and a row lock, recheck that each
  delivery is unperformed, unfinished and unclaimed, and update only its queue
  name and serialized queue field according to the loaded application job class.
  It SHALL preserve identity, arguments, attempts and schedule, leave unknown
  classes and explicit custom queues intact, and be idempotent.
  *Tests:* `spec/services/worker_settings/migrate_job_queues_spec.rb`.
  *Code:* `WorkerSettings::MigrateJobQueues`.

- [x] **RAILS-CONTROL-PLANE-048** — GoodJob queue health SHALL report each
  latency target and the oldest due, unclaimed delivery's scheduled-to-start
  wait, excluding future and active deliveries. A target breach SHALL degrade
  queue health regardless of depth; serialization and notifications SHALL retain
  the latency evidence. Temporal and agent-run depth reporting SHALL retain
  their existing semantics.
  *Tests:* `spec/services/scaling/queue_monitor_spec.rb`,
  `spec/services/scaling/queue_alert_spec.rb`.
  *Code:* `Scaling::QueueMonitor`, `Scaling::QueueAlert`.

- [x] **RAILS-CONTROL-PLANE-049** — An application job starting in a known
  latency pool SHALL log its queue, job identity, nonnegative scheduled-to-start
  delay and target without job arguments or credentials.
  *Tests:* `spec/jobs/application_job_latency_spec.rb`.
  *Code:* `ApplicationJob`.

- [x] **RAILS-CONTROL-PLANE-050** — Native GoodJob filters SHALL consume legacy
  queue names alongside their mapped latency queues without adding pools or
  execution threads. The five-second interactive pool SHALL remain isolated
  from legacy background queues. Older producers SHALL remain compatible
  during adoption; their queued deliveries SHALL NOT require an SDK restart.
  *Tests:* `spec/services/worker_settings/good_job_queues_spec.rb`,
  `spec/config/good_job_configuration_spec.rb`.
  *Code:* `WorkerSettings::GoodJobQueues`, `Paid::GoodJobConfig`.

- [x] **RAILS-CONTROL-PLANE-051** — Worker configuration lookup without a tenant
  context SHALL read the shared bootstrap account under explicit system access
  and restore the caller's RLS state. A caller with tenant context SHALL retain
  that account's settings. Stored settings SHALL override inherited environment
  values during worker startup.
  *Tests:* `spec/models/tenant_setting_spec.rb`.
  *Code:* `TenantSetting.read_worker_setting_from_db`.

- [x] **RAILS-CONTROL-PLANE-052** — Background chat workspace provisioning and
  its retry enqueue SHALL use the five-minute start pool. Context-intake
  follow-up-question generation and onboarding credential validation SHALL use
  the thirty-second start pool. These jobs SHALL NOT occupy the interactive pool;
  chat turns, tool confirmations, chat resumption and live broadcasts SHALL
  retain the five-second start target without changing execution timeouts or
  the total worker-thread budget.
  *Tests:* `spec/config/application_job_queue_priority_spec.rb`,
  `spec/jobs/chat_sessions/provision_container_job_spec.rb`.
  *Code:* `ChatSessions::ProvisionContainerJob`,
  `ChatSessions::ReenqueuePendingProvisionJob`,
  `Knowledge::ContextIntake::GenerateFollowUpQuestionsJob`,
  `Onboarding::ValidateChatApiKeyJob`.

- [ ] **RAILS-CONTROL-PLANE-053** — When a dispatcher wakeup collides with an
  existing scheduler pass, it SHALL finish without admission work or a
  concurrency-error retry. Native enqueue coalescing SHALL retain at most one
  pending wakeup without moving its schedule. The existing PostgreSQL advisory
  mutex SHALL prevent simultaneous admission work; bounded loops, priority,
  authority, quotas and resource checks SHALL remain enforced.
  *Tests:* `spec/jobs/process_run_queue_job_coalescing_spec.rb`,
  `spec/jobs/process_run_queue_job_spec.rb`, `spec/system/worker_pool_load_spec.rb`.
  *Code:* `ProcessRunQueueJob`.

- [x] **RAILS-CONTROL-PLANE-054** — In development, the dedicated GoodJob
  wrapper SHALL distinguish child process existence and readiness-marker
  existence from a fresh readiness heartbeat. When the child is live, its
  readiness marker exists, and the marker has not been rewritten for longer
  than the configured bounded window, the wrapper SHALL treat the worker as
  live-but-nonprogressing, request the child's existing graceful shutdown
  bounded by the existing forced-exit deadline, and replace it through the
  existing bounded restart path. A fresh heartbeat SHALL NOT trigger
  replacement, and operator shutdown SHALL disarm the watchdog so a health
  observation SHALL NOT shorten a signal-driven drain. Watchdog recovery
  SHALL count toward the existing restart budget; exhaustion SHALL leave
  GoodJob stopped and unready while web and Temporal roles remain running.
  The watchdog SHALL preserve GoodJob job ownership, SHALL NOT rewrite
  readiness or audit state, and SHALL log only timestamps, counts, and
  process identity. Recovery SHALL require no Overmind restart or global
  service restart.
  *Tests:* `spec/lib/dev_good_job_worker_spec.rb`.
  *Code:* `bin/dev-good-job-worker`.

- [x] **RAILS-CONTROL-PLANE-055** — When a development launcher cannot query
  Overmind through its configured Unix control socket, it SHALL treat the
  control channel as unavailable rather than unlinking the endpoint. It SHALL
  remove the socket only after an independent direct connection proves the
  listener refused or the path vanished, no same-workspace Overmind tmux owner
  remains, and the socket identity is unchanged immediately before cleanup.
  A live or uncertain endpoint SHALL be retained, diagnosed, and block a
  duplicate launch or replacement update.
  *Tests:* `spec/lib/dev_script_spec.rb`, `spec/lib/dev_update_spec.rb`.
  *Code:* `bin/dev`, `bin/dev-update`, `bin/lib/dev_supervisor.sh`.
