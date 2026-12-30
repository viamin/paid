---
parent: PAID
prefix: OBSERVABILITY
---

# Low-Level Design: Observability Stack

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment covers the current shipped observability surfaces from RDR-011:
> the Rails metrics endpoint, the application collector it exposes, the
> checked-in Prometheus/Grafana/Alertmanager assets that scrape and visualize
> those metrics, and the self-hosted log-aggregation path for Rails and worker
> processes.

## Purpose

Paid needs operational visibility into queue depth, active runs, worker
capacity, and container pressure without depending on ad hoc log scraping.
The shipped observability stack exposes Prometheus-compatible metrics from the
Rails app, publishes Temporal worker metrics separately, emits structured JSON
application logs to stdout, and checks in the infrastructure assets needed to
scrape, alert on, visualize, and search those signals.

## Rails Metrics Surface

`Api::MetricsController#show` serves `GET /api/metrics` with Prometheus text
exposition (`text/plain; version=0.0.4`). The endpoint is intentionally
unauthenticated when `METRICS_TOKEN` is unset so private-network scrapers can
read it directly; when `METRICS_TOKEN` is present, scrapers must send
`Authorization: Bearer <token>`.

The response body comes from `Metrics::PrometheusCollector.call`. The collector
is cached in `Rails.cache` for 15 seconds to bound the query load from frequent
scrapes while keeping the data fresh enough for dashboards and alerts.

## Application Collector

`Metrics::PrometheusCollector` is the Rails-side source of truth for current
application metrics. It emits:

- agent-run status counts plus active and queued totals
- current terminal agent-run outcome gauges split by success/failure and status
- current completed agent-run duration bucket/sum/count aggregates
- current completed agent-run token totals
- current completed agent-run cost totals
- unfinished/running/errored GoodJob queue depth
- active agent-container counts plus recent CPU and memory aggregates
- warm container-pool counts and effective target size
- service-container counts plus recent CPU and memory aggregates
- configured Temporal workflow/activity slot counts, running workflows, and
  workflow-slot utilization

The collector renders Prometheus HELP/TYPE headers together with the sample
lines, so the endpoint is scrape-ready without a separate metrics library.

## Checked-in Observability Assets

The repo also checks in the observability overlay and provisioning assets:

- `docker-compose.observability.yml` starts Prometheus, Grafana, Alertmanager,
  postgres-exporter, node-exporter, and cAdvisor behind the `observability`
  profile.
- `docker/observability/prometheus/prometheus.yml` scrapes the Rails `/api/metrics` endpoint, the
  Temporal worker exporter, postgres-exporter, node-exporter, and cAdvisor.
- `docker/observability/prometheus/rules/paid.yml` defines availability and capacity alerts against
  the shipped metric names, including application-level run failure-rate and
  long-duration alerts backed by collector-exported metrics.
- `docker/observability/grafana/provisioning/` and `docker/observability/grafana/dashboards/paid-overview.json`
  provision a Prometheus datasource and a default dashboard covering both stack
  health and application-level run outcomes, duration, token usage, and spend.
- `docker/observability/alertmanager/alertmanager.yml` provides the initial routing/inhibition
  configuration for those Prometheus alerts.

## Development memory investigations

The devcontainer memory profile runs Prometheus, Grafana, node-exporter,
cAdvisor, process-exporter, and postgres-exporter in a separate Compose project.
Its lifetime is independent of Rails and PostgreSQL. It attaches only Prometheus
and postgres-exporter to the existing application network; starting or stopping
monitoring does not recreate application services. Named volumes retain metrics,
dashboard state, and runtime configuration across restarts. Configuration is
copied from a small image rather than host bind mounts so the same launcher
works when Docker is controlled from inside the devcontainer.
The profile does not scrape Rails' broad metrics endpoint: a validation request
took about 26 seconds under the observed development load. It instead obtains
unfinished job counts through a narrow PostgreSQL aggregate. The monitoring role
receives SELECT only on GoodJob's queue and lifecycle timestamp columns, not
serialized job arguments. PostgreSQL's database-size collector is disabled: its
validation scrape took about 22 seconds. Temporal telemetry supplies its configured service-name
tag once; SDK automatic service-name attachment is disabled to avoid invalid
duplicate Prometheus labels.

Prometheus scrapes every 15 seconds and retains up to 14 days, bounded by a
2 GB time-series size limit. Every monitoring service has CPU and memory limits,
and its Docker logs rotate. Only the Grafana and Prometheus UI ports are
published, on host loopback. Exporter endpoints remain on the private monitoring
network. Grafana credentials and the PostgreSQL monitoring password are
generated locally in ignored, owner-only files; administrator credentials are
used only while provisioning a non-superuser, read-only `pg_monitor` role.
Credentials are seeded at runtime, never baked into an image or committed.

The memory dashboard distinguishes Docker-host VM memory from the physical
macOS host. It shows available memory, swap, individual container memory and
limits, OOM counters, container starts, process RSS, and database/job activity.
Development worker launch commands include an explicit `--mode=poll` or
`--mode=agent` argument. Workers validate that argument against any environment
mode before starting work. The exporter sees the stable mode from process
launch and assigns fixed poll, agent, or combined groups without a startup-title
race. Workers launched without a mode argument remain in the legacy group.
The RSS and swap panels use those groups; historical combined series remain
visible for older intervals.
Process groups include all matching Paid Puma and Temporal worker processes on
that Docker host, including matching additional worktrees. They are not claimed
to belong to one container. Container charts supply exact container attribution;
shared process pages must not be summed to infer physical memory consumption.
Scrape health and missing series remain visible rather than being replaced by
healthy zeroes. OOM observations identify a killed workload, not the workload
that caused host exhaustion. PgHero provides query history for the selected
incident interval; SQL text and command lines are not metric labels.
On the validated OrbStack host, a controlled container-local OOM increased the
host counter and set Docker's OOMKilled state, but cAdvisor's container OOM
counter stayed zero. The dashboard therefore uses the host OOM counter and
marks container-level OOM attribution unavailable rather than displaying that
counter as reliable evidence.

### Development memory decisions

| Decision | Rationale | Alternative considered |
| --- | --- | --- |
| Reuse standard exporters and an isolated metrics-only profile | Collects independently of Rails/DB with bounded overhead and no extra application tables. | Starting the complete log stack adds unrelated services during memory diagnosis. |
| Add process-exporter with fixed Puma and mode-specific worker groups | Separates Puma, poll-worker and agent-worker RSS/swap inside the shared app container without labels containing command lines. | Container-only metrics cannot distinguish these processes. |
| Persist configuration through a small initialization image | Avoids container-to-host bind-path mismatches when launched inside a devcontainer. | Direct repository bind mounts refer to the Docker daemon's filesystem, not the client container. |

## Self-Hosted Log Aggregation

Paid's supported self-hosted logging path is Loki plus Promtail, aligned with
the existing Compose-based observability overlay instead of a separate
deployment shape.

- `docker-compose.observability.yml` starts `loki` and `promtail` behind the
  `observability` profile alongside Prometheus, Grafana, and Alertmanager.
- `docker/observability/loki/config.yml` provides the single-node filesystem-backed Loki
  configuration used by the overlay.
- `docker/observability/promtail/config.yml` discovers Docker containers through the Docker socket,
  unwraps Docker's outer log envelope, and labels entries with Compose metadata
  such as service and project.
- `docker/observability/grafana/provisioning/datasources/loki.yml` provisions the Loki datasource so
  operators can query logs in Grafana Explore next to the existing metrics
  datasource.

## Log Emission And Query Shape

The Compose `web` and `worker` services set `RAILS_LOG_TO_STDOUT=1` and
`PAID_LOG_FORMAT=json`, which selects the checked-in JSON formatter for Rails
and background-worker processes. That formatter keeps the existing structured
`Rails.logger.info(message: ..., **metadata)` call sites as the source of truth
and serializes them as one JSON object per line with a stable top-level shape:

- `timestamp`
- `level`
- `message`
- `request_id` when a request tag is present
- any structured metadata fields passed by the caller, such as `agent_run_id`,
  `project_id`, `workflow_id`, or `job_id`

Promtail intentionally promotes low-cardinality routing metadata to labels
(`job`, `source`, `compose_project`, and `compose_service`) and also records
the current container name for troubleshooting. High-cardinality correlation
fields remain in the JSON payload so operators can query them with LogQL
`| json` filters without exploding label cardinality.

## Durable per-run failure detail vs. process logs

The JSON process-log stream above is complete but not durable across log
rotation, and it is not queryable per run once it has scrolled off. For
failures a specific `agent_run` needs to remain diagnosable for (e.g. per-LLM-
provider failures during `analyze_issue`, see `docs/intent/issue-analysis/`
`ISSUE-ANALYSIS-013`), the run itself persists a structured, redacted
`AgentRunLog` entry alongside the process-log line, so the detail survives
rotation and is groupable by a normalized category rather than free-text
messages. The structured JSON log line remains the source of truth for live
tailing/alerting; the `AgentRunLog` entry is the durable, run-scoped
counterpart — neither replaces the other.

## Run-scoped application diagnostics

Agents can retrieve read-only verification diagnostics through
`GET /api/proxy/application-diagnostics`, authenticated by the existing
run proxy credential. During active verification, the agent can first upload
its current application-log tail through the same authenticated endpoint, then
read the redacted captured tail and its own `ContainerMetric` samples before
choosing a verification outcome. Metric responses label those samples with
`subject: agent_container`: they describe the agent sandbox, including agent
and browser processes, and are run-health context rather than target-application
telemetry. The endpoint never accepts a target run,
project, or container identifier. Captured logs are limited to 32 KiB before
persistence; final recorder-owned capture supersedes the provisional log when
available after the run. Capture requests are also rate-limited per run (20
captures per rolling hour, mirroring the proxy knowledge-search limiter) so a
misbehaving container cannot drive unbounded database writes; requests past
the budget receive `429` without touching retained evidence. Results include tenant/project/run/revision/timestamp provenance and
cap lookback to one hour and samples to 100. Missing logs or metrics return an
explicit `unavailable` status. The persisted log carries a `app_log_truncated`
marker whenever the recorder hit the line or byte cap, so a caller can tell
when the tail it reads is a bounded excerpt. Log text is redacted against every
active account credential the run could use, whatever its length, before
persistence and again on retrieval; short credentials use delimiter-aware
matching so ordinary words are not rewritten. A minimum-length exemption would
leak a valid short credential to the authenticated caller. This works without
Prometheus/Loki; it does not expose Docker, files, credentials, or cross-project
queries.

## What this is not

- **Not a raw `prometheus-client` middleware install.** The current app uses a
  custom collector rather than the original draft's in-process metric objects.
- **Not a log-only monitoring story.** Structured logs complement this stack
  but do not replace the scrapeable metrics/alerts/dashboard path.
- **Not a single-process metrics source.** Temporal worker runtime metrics are
  scraped separately from the Rails `/api/metrics` endpoint.
