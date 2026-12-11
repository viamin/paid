# Worker Pool Tuning Guide

Paid uses GoodJob for background jobs and Temporal for durable agent workflows.
Their thread and activity limits are separate from Docker resource admission.

## GoodJob latency pools

Queue names state the intended wait until a due job starts, not its completion
or provider-response time. Every job, including namespaced and inherited jobs,
is reviewed in `spec/config/application_job_queue_priority_spec.rb`.

| Queue | Start target | Default threads | Work |
| --- | --- | --- | --- |
| `within_5_seconds` | 5 seconds | 1 | Chat turns, confirmations, chat resumption, live broadcasts |
| `within_30_seconds` | 30 seconds | 2 | Agent dispatch/cancellation, credential validation, user-awaited intake questions, active-container metrics, time-sensitive recovery |
| `within_5_minutes` | 5 minutes | 2 | Workspace provisioning, acceptance scheduling, ordinary automation |
| `within_1_hour` | 1 hour | 1 | Profile recalculation, historical analytics, enrichment, retention |
| `shadow_evaluation` | 1 hour | 1 | Isolated long-running external evaluations |

Targets measure waiting until execution starts, not time until completion.
Background workspace preparation, intake-question generation and credential
validation stay outside the single interactive thread.

The seven threads run in isolated pools within one external GoodJob process.
Queues do not reserve physical memory. Background container admission must
separately preserve the interactive resources defined by the execution-admission
intent; these worker slots do not establish that unfinished guarantee.

### Configuration

| Variable | Default | Meaning |
| --- | --- | --- |
| `GOOD_JOB_EXECUTION_MODE` | `async_server` | The devcontainer overrides this with the dedicated `external` worker |
| `GOOD_JOB_MAX_THREADS` | `7` | Total execution-thread ceiling |
| `GOOD_JOB_QUEUES` | `within_5_seconds:1;within_30_seconds:2;within_5_minutes:2;within_1_hour:1;shadow_evaluation:1` | Isolated pools; semicolons separate them |
| `GOOD_JOB_POLL_INTERVAL` | `3` | Fallback poll interval, in seconds |
| `GOOD_JOB_SHUTDOWN_TIMEOUT` | `25` | Graceful drain window, in seconds |
| `GOOD_JOB_ENABLE_CRON` | `true` | Enable periodic jobs |

Stored tenant worker settings override environment values. Historical pool names
normalize before budget reconciliation: default/metrics become thirty-second,
maintenance/knowledge become five-minute, and low_priority becomes hourly.
This maps allocations, not individual jobs; the reviewed job class owns routing.
Every latency pool and shadow evaluation keeps one slot. Surplus threads are
trimmed from slower pools first. A ceiling below five, malformed allocation, or
custom-pool allocation that cannot fit its protected minimum fails startup.

Native consumer filters also serve the historical names within those same
pools: thirty-second includes default/metrics, five-minute includes
maintenance/knowledge, and hourly includes low_priority. These aliases add no
threads and keep older producers working during adoption. The interactive pool
has no legacy aliases. Legacy deliveries remain visible under their stored names
until migrated; they can occupy the mapped background slots.

For an external worker, size `DB_POOL` for execution threads plus GoodJob's
utility connections and any job subthreads. `bin/jobs` verifies and grows its
pool at startup. In-process jobs additionally share the web process's connection
budget. Check the PostgreSQL server connection ceiling across all processes.

### Adopting the queue change

1. Record current process identities, source, allocation and queued deliveries.
2. Replace the GoodJob worker through its supported supervisor and ordinary
   graceful shutdown contract. Verify the new filters and effective seven-thread
   allocation; stored settings override the supervisor's inherited environment.
   Legacy aliases keep existing agent producers compatible, so this queue change
   does not require stopping their SDK workers.
3. From qualified source, run
   `bin/rails runner 'puts WorkerSettings::MigrateJobQueues.call.to_json'`.
   Each invocation visits at most 500 unclaimed legacy deliveries. Repeat while
   migration progresses; inspect any remaining unknown classes or claimed work.
4. Inspect remaining active or unknown deliveries; legacy filters continue serving
   work that migration deliberately preserves.
5. Confirm the live scheduler pools, native starts, web health and memory evidence.

Migration uses GoodJob's execution advisory lock and a row lock. It preserves
identity, arguments, attempts, schedules and active ownership, updating only a
legacy queue and its serialized queue field. Finished, performed, claimed,
unknown-class and custom-queue deliveries are left intact. Do not retire an old
filter while its remaining deliveries lack a supported disposition. Changing a
class declaration alone does not migrate persisted deliveries.

### Measurements and tuning

The Queue Health frame reports due queue depth and oldest wait against its
latency target. Future scheduled and active deliveries are excluded. Target
breaches degrade queue health even when only one job waits. Native starts log
`jobs.queue_latency` with identity, queue, delay and target, without arguments.
The periodic monitor is sampled; it does not prove continuous five-second
compliance. Measure actual start-delay percentiles as well as overdue pending
work, execution duration, provider cooldown and agent resource-admission waits.

Keep long-running evaluations isolated. Increasing a thread count permits more
simultaneous job allocations and database connections; queue metadata itself is
not the material memory cost. Check memory/OOM signals before increasing
concurrency. The existing scaling advisor recommends pool sizes but does not
resize live infrastructure.

## Temporal Worker Configuration

The Temporal worker runs as a separate process (`bin/temporal_worker`) that executes
durable workflows and activities.

Set `TEMPORAL_WORKER_MODE=poll`, `TEMPORAL_WORKER_MODE=agent`, or
`TEMPORAL_WORKER_MODE=both` to control which worker set boots. The default mode
is `both`. `bin/dev` uses two dedicated processes from `Procfile.dev`, one with
`TEMPORAL_WORKER_MODE=poll` and one with `TEMPORAL_WORKER_MODE=agent`.

### Environment Variables

| Variable | Default | Description |
|---|---|---|
| `TEMPORAL_WORKER_MODE` | `both` | Run only the `poll` worker, only the `agent` worker, or both |
| `TEMPORAL_WORKFLOW_SLOTS` | `20` | Max concurrent workflow tasks |
| `TEMPORAL_ACTIVITY_SLOTS` | `4` | Max concurrent activity executions (agent worker) |
| `TEMPORAL_LOCAL_ACTIVITY_SLOTS` | `=TEMPORAL_ACTIVITY_SLOTS` | Max concurrent local activity executions (agent worker) |
| `TEMPORAL_POLL_ACTIVITY_SLOTS` | `4` | Max concurrent activity executions (poll worker) |
| `TEMPORAL_POLL_LOCAL_ACTIVITY_SLOTS` | `=TEMPORAL_POLL_ACTIVITY_SLOTS` | Max concurrent local activity executions (poll worker) |
| `TEMPORAL_MAX_CONCURRENT_ACTIVITY_TASK_POLLS` | `=TEMPORAL_ACTIVITY_SLOTS` | Concurrent activity task pollers |
| `TEMPORAL_MAX_CONCURRENT_WORKFLOW_TASK_POLLS` | `=TEMPORAL_WORKFLOW_SLOTS` | Concurrent workflow task pollers |
| `TEMPORAL_GRACEFUL_SHUTDOWN_PERIOD` | `30` | Seconds for graceful shutdown |
| `TEMPORAL_FORCE_EXIT_BUFFER_SECONDS` | `10` | Extra seconds before forced exit |

### Activity Slots

Activity slots are the primary throughput bottleneck. Each activity slot represents
one concurrent agent execution (container launch, monitoring, teardown). Activities
are I/O-bound (waiting on Docker and LLM APIs), so more slots improve throughput
linearly up to the database connection limit.

**Key constraint** (heartbeat-enabled regular activity slots can hold **two** connections — see below):

- `TEMPORAL_WORKER_MODE=poll`:
  `DB_POOL >= TEMPORAL_POLL_ACTIVITY_SLOTS + TEMPORAL_POLL_LOCAL_ACTIVITY_SLOTS + TEMPORAL_POLL_ACTIVITY_SLOTS + 2`
- `TEMPORAL_WORKER_MODE=agent`:
  `DB_POOL >= TEMPORAL_ACTIVITY_SLOTS + TEMPORAL_LOCAL_ACTIVITY_SLOTS + TEMPORAL_ACTIVITY_SLOTS + 2`
- `TEMPORAL_WORKER_MODE=both`:
  `DB_POOL >= (TEMPORAL_ACTIVITY_SLOTS + TEMPORAL_LOCAL_ACTIVITY_SLOTS + TEMPORAL_POLL_ACTIVITY_SLOTS + TEMPORAL_POLL_LOCAL_ACTIVITY_SLOTS) + (TEMPORAL_ACTIVITY_SLOTS + TEMPORAL_POLL_ACTIVITY_SLOTS) + 4`

The fixed `+2`/`+4` headroom covers the Temporal SDK's polling and internal threads
for the selected worker set. The additional regular-activity-slot term is separate:
long-running activities that use `Activities::BaseActivity#with_periodic_heartbeat`
run their work in a helper thread so the activity thread can keep heartbeating. Once
that helper thread touches Active Record it can hold its own connection concurrently
with the activity's main thread. Today that includes `RunAgentActivity` on the agent
queue plus long-running poll activities such as issue/PR/security scans, so budget one
extra connection per regular activity slot on each selected worker set. `bin/temporal_worker` computes this
minimum via `Paid::TemporalWorkerConfig.min_required_db_pool` and **auto-corrects the
primary pool size at boot** if `DB_POOL` is below it (refusing to start only if the
resize fails). Setting `DB_POOL` at or above the minimum avoids the boot-time resize.

**Server-side ceiling**: `DB_POOL` governs one process's pool, but every process
(web, GoodJob, each Temporal worker) opens its own connections against the *same*
PostgreSQL server, which has its own `max_connections` cap. The sum of all process
pools — plus Temporal's own server connections — must stay under `max_connections`,
or runs fail with `remaining connection slots are reserved` / `too many clients`.
The devcontainer raises this to 200 (`.devcontainer/compose.yaml`); **production must
set `max_connections` at its own database layer** (managed-DB parameter group or
`postgresql.conf`) — the devcontainer change does not affect it.

### Workflow Slots

Workflow slots are lightweight (in-memory deterministic replay). The default of 20
is generous for most deployments. Only increase if you see workflow task backlog
growing in the Temporal UI.

## Deployment Sizing Recommendations

### Small (1-2 vCPU, 2-4 GB RAM, single server)

Suitable for solo developers or small teams with fewer than 10 concurrent agent runs.

```env
# Web server
WEB_CONCURRENCY=1
RAILS_MAX_THREADS=3

# GoodJob (in-process)
GOOD_JOB_EXECUTION_MODE=async_server
GOOD_JOB_MAX_THREADS=7
GOOD_JOB_QUEUES=within_5_seconds:1;within_30_seconds:2;within_5_minutes:2;within_1_hour:1;shadow_evaluation:1
GOOD_JOB_POLL_INTERVAL=5

# Temporal worker
TEMPORAL_WORKFLOW_SLOTS=10
TEMPORAL_ACTIVITY_SLOTS=4
TEMPORAL_LOCAL_ACTIVITY_SLOTS=2

# Database
DB_POOL=20
```

### Medium (4 vCPU, 8 GB RAM, single or dual server)

Suitable for teams with 10-50 concurrent agent runs.

```env
# Web server
WEB_CONCURRENCY=2
RAILS_MAX_THREADS=5

# GoodJob (separate worker recommended)
GOOD_JOB_EXECUTION_MODE=external
GOOD_JOB_MAX_THREADS=11
GOOD_JOB_QUEUES=within_5_seconds:2;within_30_seconds:3;within_5_minutes:3;within_1_hour:2;shadow_evaluation:1
GOOD_JOB_POLL_INTERVAL=3

# Temporal worker
TEMPORAL_WORKFLOW_SLOTS=20
TEMPORAL_ACTIVITY_SLOTS=8
TEMPORAL_LOCAL_ACTIVITY_SLOTS=4

# Database
DB_POOL=30
```

### Large (8+ vCPU, 16+ GB RAM, multi-server)

Suitable for organizations with 50+ concurrent agent runs. Run dedicated processes
for web, GoodJob, and Temporal workers.

```env
# Web server (per instance)
WEB_CONCURRENCY=auto
RAILS_MAX_THREADS=5

# GoodJob (dedicated worker process)
GOOD_JOB_EXECUTION_MODE=external
GOOD_JOB_MAX_THREADS=20
GOOD_JOB_QUEUES=within_5_seconds:2;within_30_seconds:5;within_5_minutes:8;within_1_hour:4;shadow_evaluation:1
GOOD_JOB_POLL_INTERVAL=1

# Temporal worker (scale horizontally with multiple worker processes)
TEMPORAL_WORKFLOW_SLOTS=50
TEMPORAL_ACTIVITY_SLOTS=16
TEMPORAL_LOCAL_ACTIVITY_SLOTS=8

# Database (sized for web + GoodJob + Temporal combined)
DB_POOL=50
```

## Monitoring

### GoodJob

- **Dashboard**: Mount `GoodJob::Engine` at `/good_job` for a web UI showing queue depths, execution times, and error rates.
- **Key metrics**: Queue latency (time from enqueue to execution start), job error rate, thread pool utilization.
- **Alert on**: Start latency exceeding each queue target; track error rate separately.

### Temporal

- **Dashboard**: Temporal UI at `TEMPORAL_UI_URL` (default `http://localhost:8080`).
- **Key metrics**: Workflow task backlog, activity task backlog, schedule-to-start latency.
- **Alert on**: Activity schedule-to-start latency exceeding 60s (indicates insufficient activity slots).

## Tuning Methodology

1. **Validate configuration first**: Run the worker pool validation specs (`spec/system/worker_pool_load_spec.rb`) to confirm the expected thread and slot limits are configured correctly.
2. **Identify the bottleneck**: Check if jobs are waiting in queue (increase threads) or if the database is saturated (reduce threads, add read replicas).
3. **Adjust incrementally**: Change one variable at a time and measure the impact on queue latency and throughput using runtime monitoring or a dedicated load test.
4. **Monitor connection usage**: `SELECT count(*) FROM pg_stat_activity` should stay well below `max_connections`.
