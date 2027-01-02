# Deploy Paid to a private cloud VM with Kamal

Keep the current local Paid installation serving and running agents while
bringing up an independent cloud installation. Use one x86 VM on Hetzner or
DigitalOcean for Rails, GoodJob, both Temporal worker roles, PostgreSQL, and
self-hosted Temporal. Keep agent Docker, images, and workspaces local. Start with
4 GB RAM and use the rehearsal to decide if the VM needs more headroom.

The pilot uses a Hetzner CX33 in Falkenstein and targets the local QNAP
Container Station daemon. The QNAP needs first-time tailnet enrollment and
had not been tested as a runner when the pilot began. Record fresh evidence
for this NAS before connecting the pilot.

On December 23, 2026, the operator reported that the QNAP at
`100.86.108.81` ran the existing AMD64 agent image on Docker
`27.1.2-qnap16` and that the authenticated Docker `/_ping` from the
CX33 returned `OK`. An unauthenticated request was rejected with
`certificate required`. The operator also reported `OK` from an AMD64
Docker smoke-test container running as UID/GID 1000 with the read-only
certificate mount. The pilot uses the certificate name `ElGuapo` and
maps it to the QNAP's tailnet IP. The full agent run remains pending.

During the December 23 pilot, Kamal started PostgreSQL, Redis, and
self-hosted Temporal on the CX33. PostgreSQL accepted connections, Redis
returned `PONG`, and Temporal reported `SERVING` with the `paid-pilot`
namespace registered. Tailscale Serve returned HTTP 502 while Rails was
still building. A QNAP container on `paid_agent` reached the same endpoint
using `--dns 100.100.100.100`. The default container DNS lookup failed,
so the normal Paid-provisioned callback still needs verification.

The AMD64 Rails image for revision `d28b4a833` was pushed to the
private `ghcr.io/viamin/paid-pilot` package. The manifest digest is
`sha256:dece94132d90c7f548d1f966095fa82a0490b2bf3573051d9345a6c339d34ca1`.
The pilot build used a node-build release with the pinned Node definition,
preserved the vendored Ferrum directory and created the log directory
before assets compilation. Kamal's remote pull was blocked by the
forwarded SSH agent closing the signing request. The Rails roles had not
booted as of this check, and the tailnet endpoint returned HTTP 404.

On December 24 the operator restored SSH signing and the pilot reached
its first healthy Rails boot. The deploy files were recreated under the
ignored `.local/paid-cloud-pilot/` directory. The production Rails
databases were created individually after the initial PostgreSQL
bootstrap stopped, and the repository's cache SQL was loaded into the
empty cache database. The pilot uses fresh Rails credentials, private
Qdrant, and the production provisioning limits. The sample account's
default password was disabled and subsequent boot uses migrations and
prompt sync without sample seeds.

The deployed image is `ghcr.io/viamin/paid-pilot:d28b4a833-redis`
at `sha256:3d6f0483f6888bcae053407a60c947eab35fd0261f5be277317dda1f72b8dae8`.
Its additional layer declares and installs the locked Redis gem. Both
workers received the explicit source SHA to establish their boot
identity. Tailscale HTTPS `/up` returned 200, both workers published
readiness with zero restarts and appeared in their respective Temporal
queue poller lists, and local Paid's `/up` returned 200. QNAP callback
DNS was then changed in Container Station. The operator reported that a
fresh `paid-agent:latest` container on `paid_agent` resolved
`github.com` and received HTTP 200 from the pilot without a per-container
DNS override. An authenticated callback from a Paid-provisioned agent
and an end-to-end sandbox run remain pending.

On December 24, the pilot's first onboarding chat failed after retrieving
its credential. QNAP's old agent image had agent-harness 0.34.1 and lacked
`AgentHarness::Api::ChatTransport`. The replacement was built for AMD64
from Paid revision `d28b4a833` with agent-harness 0.46.3 at
`4cd258ce647ea110f274a03a1c7198fab4bbd30b`. The LAN import over mutual
TLS completed and the slower Tailscale transfer was stopped. QNAP Docker
`27.1.2-qnap16` now resolves `paid-agent:latest` to
`sha256:789597a35f7f8844b8599823d508c0c32fe8dc78492e553e6ef8c83bb46b9b7d`.
On `paid_internal`, a read-only container running as agent with all
capabilities dropped instantiated ChatTransport and received HTTP 200
from the pilot. This was a connectivity check.

On December 27, the pilot used the Rails image `343d796d7-checkout` and
the QNAP agent manifest
`sha256:a6ff2d5455c450e0a0cb97003f4293e544c596469421e989ca57bd846ffaf18d`.
The QNAP image selected legacy iptables to match the NAS kernel and gave
the agent read and execute permission on the Git helper. The pilot verified
the Codex API-key runner through the browser. Claude run 25 opened
[PR #38](https://github.com/viamin/volunteer-internet-firefighters/pull/38)
and Paid cleaned up its container, worktree, and volume. These results
apply to the pilot images, which included local build changes.

The December 28 restore rehearsal recovered five PostgreSQL databases in
isolation using separate temporary dumps. On December 30 the scheduled poll
recorded the GitHub update to PR #38 after about 62 seconds. A coordinated
backup, recovery of the remaining stores, and verification of comment
processing are still pending.

`Browser → Tailscale Serve → kamal-proxy → Rails`

`Cloud Paid processes → Tailscale → local Docker over mutual TLS`

`Local agent containers → Tailscale HTTPS → Rails secrets proxy`

## 1. Record the local baseline

1. Record the running app and worker revisions, image tags, database and
   Temporal versions, namespace, queues, schedules, active workflows, and
   active or queued agent runs. Record each Docker backend identifier and its
   host. Identify the provider authentication modes and ancillary services you
   actually use, including Redis, Qdrant, previews, and any stored artifacts.
2. Inventory GitHub integrations and which issue, PR, review, comment, merge, and
   installation events you rely on. The cloud pilot will use a disposable repo
   and separate credentials scoped to it.
3. Record the current local agent concurrency and resource usage. During the
   pilot, check that the local UI, workers, and existing agent runs remain
   healthy. Confirm that the live installation does not use the QNAP backend
   before giving the pilot its Docker endpoint. If it already uses the QNAP,
   use a separate daemon or move the NAS exclusively to the pilot after
   draining its live workloads. Sharing the daemon can let reconciliation
   touch the other installation's containers. Keep the pilot within spare
   local capacity.
4. Choose the committed Paid revision to build and record the resulting image
   digest. Keep the first deployment separate from runtime and schema changes
   wherever possible. Run the repository's normal CI checks for the revision
   under test and keep the result with the rehearsal evidence.

## 2. Provision and restrict the VM

1. Create the VM and enable provider console recovery. Join the VM and the
   isolated local runner to the tailnet with distinct device identities.
2. Allow your user to reach VM HTTPS and administrative SSH over Tailscale.
   Allow the VM to reach only the pilot runner's Docker TLS listener on TCP
   2376. Allow the pilot runner to reach cloud HTTPS for callbacks. Review
   existing broad grants since any matching grant can allow access.
3. Deny inbound public traffic at the provider firewall on IPv4 and IPv6.
   Use tailnet SSH for Kamal, and confirm it works before relying on it.
   Keep outbound access for Tailscale, image pulls, GitHub polling, and the
   required provider APIs. Keep Tailscale Funnel disabled.
4. From the QNAP's local web interface, identify its CPU architecture and
   install the matching stable QPKG using App Center → Install Manually.
   Follow the [current Tailscale QNAP instructions](https://tailscale.com/docs/integrations/qnap)
   for the package download and sign-in. Join the same tailnet as the CX33,
   approve the device if required, and record its new address from Machines.
   Keep subnet routing and exit-node advertisement disabled. Use the new
   address for the pilot even if an old SSH alias exists.
5. On the pilot runner, follow the [remote Docker guide](remote-docker-setup.md)
   for certificate SANs, client certificates, networks, and the agent image.
   On the QNAP, first record `uname -m` and the Container Station Docker
   version, then verify the listener and certificates for the actual tailnet
   address. Build the agent image for that architecture on the devcontainer
   builder and load it into Container Station. Start with one pilot run.
   Restrict the Docker listener to the cloud VM identity. Set up the pilot
   networks from scratch and preserve the guide's proxy-mode restrictions.
   Check that Docker containers can resolve the cloud HTTPS hostname and route
   to it through the runner. A host-level curl alone is insufficient.

## 3. Prepare the Kamal destination and backing services

1. Create a destination such as `config/deploy.cloud-pilot.yml` from
   [Paid's existing roles](../../config/deploy.yml). Use a distinct service
   name such as `paid-pilot`, the VM's tailnet address, and an authenticated
   private image registry. Inspect the merged destination because base roles
   and settings can carry through. Explicitly disable `preview_tunnel` for
   this pilot, or supply a separate complete deployment config with
   `-c path/to/deploy.yml` in place of `-d cloud-pilot`. Keep
   `web`, `job`, `worker_poll`, and `worker_agent`.
2. Put the production Rails image on that registry. Supply separate pilot
   Rails credentials and database secrets through Kamal's secret mechanism.
   Set `CONTAINER_BACKEND=remote` in the environment rendering the existing
   deploy template. Wire `REMOTE_DOCKER_HOST`, `REMOTE_DOCKER_IDENTIFIER`,
   and the certificate and key file settings from the remote Docker guide.
   Mount the files read-only for each role that needs them and use paths
   inside the container. Keep the VM Docker socket out of those roles.
   Set `PAID_PROXY_EXTERNAL_URL` to the pilot's full Tailscale HTTPS URL.
3. Configure a PostgreSQL accessory with a durable volume and separate roles
   for Rails and Temporal. Keep PostgreSQL on Kamal's Docker network with
   no host port. Create the three Rails production databases from
   [database.yml](../../config/database.yml), set `DB_HOST` and supply
   `PAID_DATABASE_PASSWORD` as a secret. Prepare the DBs and verify schema
   initialization before workers consume tasks. Use a separate short-lived
   administrator connection for provisioning.
4. Create separate PostgreSQL databases for Temporal persistence and
   visibility. Follow the [Temporal deployment guide](https://docs.temporal.io/self-hosted-guide/deployment)
   for explicit schema initialization and a pinned, compatible server image.
   Run Temporal as a Kamal accessory with its frontend on the private Docker
   network. Use a fresh namespace, verify health and visibility, then set
   `TEMPORAL_ADDRESS`, `TEMPORAL_NAMESPACE`, and the two queue settings
   consistently across Paid roles. Keep both worker modes from the existing
   deploy template. Add Redis or Qdrant on the private network if required by
   the pilot's features. Keep Temporal UI and previews off for the pilot unless
   needed for an acceptance test, in which case give them tailnet-only access.
5. For initial boot set `GOOD_JOB_ENABLE_CRON=false` and explicitly override
   `GOOD_JOB_BOOTSTRAP_ON_START=false` on the job role. Start with empty Paid
   databases, an empty Temporal namespace, and pilot-only GitHub and provider
   credentials. The GoodJob flags control cron and startup bootstrap. Existing
   jobs and Temporal schedules are separate sources of automation, which is
   why the pilot starts with fresh state.

## 4. Boot the pilot privately

1. In the pilot config, set `proxy.ssl: false` and configure
   `proxy.run.bind_ips: [127.0.0.1]` with `proxy.run.http_port: 8080` and `proxy.run.https_port: 8443`.
   Set the proxy host to the VM's full Tailscale HTTPS hostname. For the
   pilot, use `proxy.response_timeout: 180` and set `HTTP_WRITE_TIMEOUT: "180"`
   on the web role. The browser runner check took 66 seconds with QNAP, too
   long for the default proxy timeout. Ensure port
   443 belongs to Serve rather than conflicting with a Kamal host binding.
   Check the actual rendered config and bindings against the
   [Kamal 2.12 proxy reference](https://github.com/basecamp/kamal/blob/v2.12.0/lib/kamal/configuration/docs/proxy.yml).
2. Review `bin/kamal config -d cloud-pilot` in a private terminal since the
   resolved config can include secrets. Check SSH and registry access.
   Use Kamal's [accessory commands](https://kamal-deploy.org/docs/configuration/accessories/)
   to boot and initialize PostgreSQL and Temporal in dependency order. Once
   ready, bring up the app with `bin/kamal setup -d cloud-pilot`. Verify
   Rails boot and both worker registrations before enabling any pilot schedule.
3. On the VM, run `sudo tailscale serve --bg http://127.0.0.1:8080` and
   inspect `tailscale serve status`. Tailscale terminates HTTPS. Verify that
   Rails sees the correct scheme and hostname, and that login, redirects,
   cookies, and WebSockets work through Serve. If there is a proxy-header
   issue, resolve it before exposing login or handing the URL to an agent.
   [Tailscale Serve reference](https://tailscale.com/docs/reference/tailscale-cli/serve)
4. Set up a single pilot project and runner. Supply the selected agent
   image's registry digest through `PAID_AGENT_RUNTIME_DIGESTS` on all
   roles. Verify that the runner can start this digest without pulling it.
   Keep a recoverable copy of the image outside the runner before cutover.
   Keep auto-pick, auto-merge, and
   other unattended writes disabled until their individual test cases.
   Leave the existing local deployment, credentials, webhooks, and scheduler
   serving their normal projects.

## 5. Pass the acceptance checks before scheduling cutover

Record each result with the revision and image digest, VM and runner, command
or UI path, expected and observed result, and relevant run or workflow IDs.
Redact credentials. Mark unexercised features as pending or out of scope with
the operating consequence. Use the pilot results above as evidence only for
the paths exercised on those image versions.

| Check | Passing evidence |
| --- | --- |
| Local continuity | The local UI and worker health stay normal and an existing or representative local run completes during the pilot. Cloud logs and sandbox repo activity show only pilot work. |
| Private ingress | Your tailnet device can sign in and load the UI. An unauthorized tailnet device cannot reach it. From outside the tailnet confirm that the VM's public IPv4 and IPv6 cannot reach SSH, HTTP/S, PostgreSQL, Temporal, Redis, Qdrant, preview, or metrics listeners. Check the actual Docker and host bindings and that Funnel is off. |
| Remote Docker identity | From a cloud app container with the configured mounts, run `bundle exec rake remote_docker:test_connection`. Confirm the pilot backend identity and that a client without an authorized certificate cannot connect. Verify the agent image and Docker networks on the pilot host. |
| Storage and workers | Rails prepares primary, cache, and cable DBs. Temporal frontend and visibility are healthy, and both queues have the intended pollers. Verify GoodJob processes a pilot job. Confirm only intentional pilot schedules exist. |
| Proxy and agent isolation | From a real restricted pilot agent container, confirm DNS and TLS to Paid, valid run-scoped credential use, rejection of a missing or expired token, and expected egress restrictions. Confirm the browser-facing UI requires application login. |
| Full agent lifecycle | Use Paid's normal UI to start a run against the sandbox repo. Confirm queueing, checkout and execution on the local daemon, provider auth, streamed logs, test execution, result or sandbox PR, and cleanup of owned containers and workspace resources. Exercise every provider auth mode you depend on. |
| Concurrency and capacity | Run several pilot jobs within spare local capacity. Confirm them on the intended runner and check VM RAM, swap, OOM logs, database connections, disk use, queue latency, and steady log streaming. Compare local control-plane overhead before estimating capacity gains. |
| Cancel, retry, restart | Cancel one pilot run and check status and cleanup. Interrupt another by disconnecting only the pilot runner, then reconnect. Restart a pilot worker and Temporal in separate tests. Verify expected resume, bounded retry, or visible failure and cleanup without duplicate PRs or side effects. Test a Kamal redeploy with a pilot run in flight using the worker drain procedure. |
| GitHub without public webhooks | Exercise the sandbox issue, PR, review, comment, merge, and installation changes the live workflow requires. Record which scheduled polls reconcile each event and the observed delay. If a required event is webhook-only, resolve it or explicitly defer that capability before cutover. |
| Backup and restore | Back up Rails databases and Temporal persistence and visibility, plus any required artifacts or ancillary stores. Restore into disposable databases and an isolated namespace or server environment with workers fenced and no live write credentials. Verify Rails sign-in and encrypted record readability with the right keys, expected records, workflow histories, schedules, and visibility. Record timing and cross-store snapshot consistency. |
| Reboot and rollback rehearsal | Reboot only the pilot VM. Verify private ingress, persisted data, service readiness, workers and a fresh agent run. Rehearse a failed release and returning to the previous app image, and confirm the previous image can use the resulting schema or demonstrate restoration. |

## 6. Rehearse release deployments before production cutover

The pilot can run with manual Kamal deployments. Before moving live work to
the cloud, prove that merging a Release Please PR into `main` starts one
production deployment for the resulting release. Keep production deployment
disabled until cutover. The [current workflow](../../.github/workflows/release-please.yml)
creates releases and needs a deployment job.

### Production trigger

1. In the existing Release Please workflow, expose the root package's
   `release_created`, `tag_name`, and `sha` outputs to a dependent job. Require
   a successful `push` to `main` with `release_created == 'true'`. Ordinary
   merges, release PR updates, and manual dispatches must skip production.
   Use the same workflow because the default `GITHUB_TOKEN` can suppress
   [downstream release events](https://github.com/googleapis/release-please-action#github-credentials).
2. Verify the tag resolves to the released commit. Build and test that
   revision, record its immutable image digest, and deploy that image with
   Kamal. Set `PAID_DEPLOYED_REVISION` to the full release SHA for all roles.
   Serialize deployments per destination and skip an already deployed digest.
3. Use a protected production environment with its own credentials and a
   deployment runner that can reach the VM privately over Tailscale. Keep
   the pilot and production destinations, secrets, and access policies
   separate. Confirm the runner can authenticate unattended.
4. Check migrations, `/ready`, GoodJob, both Temporal workers, and the
   deployed revision. Record the release, digest, destination, and outcome.
   Stop on failure and follow the rehearsed rollback procedure, including
   the schema compatibility check before returning to an older image.

### Pilot rehearsal

Use a manual, pilot-only entry point to run the same build and Kamal steps
against the existing Hetzner pilot. Select an existing release tag and
verify its SHA. The rehearsal must have no production credentials or route
to production. Exercise the automatic trigger with a disposable repository
and a test Release Please PR so the rehearsal creates no Paid release.

Record evidence that an ordinary merge skips deployment, a release PR merge
deploys the expected digest exactly once, and a retry does not repeat a
successful rollout. Check private access, all four process roles, and a
fresh QNAP sandbox run. Simulate a failed rollout and verify recovery.
Keep this evidence with the [acceptance checks](#5-pass-the-acceptance-checks-before-scheduling-cutover).

## 7. Cut over in a separate window

1. Keep the local installation authoritative until the acceptance checks pass
   and you have selected a migration window. Decide whether you need closed
   workflow history online. Prefer draining active runs. If an execution
   cannot finish before cutover, verify a migration procedure that preserves it
   or postpone the move. Starting a new namespace leaves existing histories
   and schedules on the old server.
2. Pause new admissions and scheduled dispatch locally. Quiesce workers using
   the [worker operations guide](local-rolling-workers.md) and
   [readiness and shutdown guidance](../SCALING.md#worker-readiness-signals).
   Check for active runs, pending tasks, GoodJob jobs, and Temporal schedules.
   Fence local writes before the final backup. Keep a recoverable local copy
   of the data, image, and configuration.
3. Restore into a freshly prepared cloud destination with writers paused.
   Map the local Rails DBs to the production database names. Rehearse and
   apply the correct Rails encryption configuration for existing records.
   Preserve backend identifiers needed by stored runs and use the verified
   remote runner configuration. If retaining Temporal state, restore
   persistence and visibility from a consistent snapshot and verify namespace,
   histories, and paused schedules before enabling consumers. If starting fresh,
   record the history retention decision and rebuild the required schedules.
4. Verify the restored UI and data, then bring up cloud workers and run a
   controlled smoke run before enabling unattended work. Enable scheduler and
   automation only on the cloud installation. Verify the cloud starts and polls
   the intended work, the local Docker host runs it, and the old installation
   has no write authority or active dispatchers. Recheck public ingress.
5. If the cloud has accepted no live writes, roll back by fencing cloud writers
   and resuming the old local instance from its known checkpoint. Once the
   cloud has accepted live writes, pause it and reconcile database changes,
   queued work, workflow state, and external side effects before reopening
   local writers. Keep the old installation recoverable until that rollback
   window closes.
6. Enable release-triggered deployment only for the verified production
   destination. Check the first live release against the recorded pilot
   results and retain its deployment evidence.

No VM or production deployment existed when this runbook was drafted. A
successful devcontainer test is evidence for that environment. The private
pilot, restore rehearsal, and cutover checks demonstrate the cloud topology.
