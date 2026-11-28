# Remote runner provider trial

Status: proposed walkthrough; setup and acceptance checks have not run.
Prepared: 2026-11-28. Duration: 30 measured days after acceptance.

## Goal and boundaries

Compare Hetzner and DigitalOcean for running Paid agents while Paid's control
plane and persistent services remain on the laptop. Measure cost, delivery
outcomes, speed, reliability, and maintenance effort. Preserve a path to hosting
the control plane and adding runners later.

This trial establishes remote execution. It does not establish a separate
production deployment, customer readiness, or production acceptance evidence.
Keep existing local data intact. Do not reset or load a database for this trial.

Prefer security controls we can maintain ourselves. Start with direct WireGuard
and Docker mutual TLS. Use Tailscale if direct networking becomes fragile or
requires broad access rules. WireGuard is a VPN; Wireshark is a traffic analyzer.

## 1. Select and price the servers

- [ ] Obtain current quotes for these two configurations.
- [ ] Save the quotes, included transfer, hourly rates, monthly caps, taxes,
  backup options, and IP charges in the trial record.
- [ ] Confirm a spending ceiling before purchasing. Include model costs.

| Provider | Plan | Region | CPU / RAM / disk | Previously retrieved base monthly price |
| --- | --- | --- | --- | --- |
| Hetzner | CPX32 | Helsinki | 4 shared vCPU / 8 GB / 160 GB | $35.49 |
| DigitalOcean | Basic Regular | Nearby US region | 4 shared vCPU / 8 GiB / 160 GiB | $48.00 |

These prices are investigation references, not guaranteed checkout prices.
Hetzner IPv4 was $0.60/month, making the combined reference cost $84.09 before
tax, backups, transfer overages, and model usage. Check whether any additional
address charge applies to the selected DigitalOcean configuration.

If available before setup, Hetzner CX33 is a cheaper alternative: 4 shared vCPU,
8 GB RAM, and 80 GB disk. Its published schedule listed $9.99/month, but the
website marked it unavailable during investigation. Confirm price and capacity
in the console. Choose one Hetzner plan and freeze it for the trial.

This compares candidate deployments, including their different regions. It does
not isolate provider hardware performance from network latency. A US laptop can
use a European runner; callback and proxy latency must be measured.

Price sources:

- [Hetzner pricing data](https://www.hetzner.com/_resources/app/data/bench/cloud_data.json)
- [Hetzner published price adjustment](https://docs.hetzner.com/general/infrastructure-and-availability/price-adjustment/)
- [Hetzner cost-optimized plans](https://www.hetzner.com/cloud/cost-optimized/)
- [Hetzner IP pricing](https://docs.hetzner.com/general/infrastructure-and-availability/ipv4-pricing/)
- [DigitalOcean Droplet pricing](https://www.digitalocean.com/pricing/droplets)

## 2. Prepare accounts and the trial record

- [ ] Enable MFA on both cloud accounts; save recovery codes securely.
- [ ] Create dedicated trial projects where supported and enable billing alerts.
  Alerts do not guarantee a hard spending cap.
- [ ] Use separate SSH credentials for administration and protect private keys.
- [ ] Keep provisioning API tokens off runners; revoke temporary tokens after use.
- [ ] Record laptop OS, devcontainer networking, Paid revision and dirty state,
  chosen regions, server IDs, and the intended monthly ceiling.
- [ ] Back up Paid's local persistent data and encryption keys securely using
  the existing backup procedure. Confirm how restoration would be performed.

Store evidence locally in a private location outside source control. Do not put
tokens, private keys, raw model payloads, or sensitive repository content into
the shared trial report. No additional telemetry service is required.

## 3. Provision matching hosts

- [ ] Create one x86 Ubuntu 24.04 LTS VM per provider.
- [ ] Install security updates and the same supported Docker Engine version.
- [ ] Create an administrative user with key-based SSH access.
- [ ] Verify that user works before disabling password SSH and root SSH login.
- [ ] Configure security updates and decide when reboots may occur.
- [ ] Confirm clock synchronization and service restart behavior.
- [ ] Start with one concurrent agent per runner.

Do not install Paid's database or provider credentials on these hosts. A runner
should contain only the execution environment and disposable workspaces needed
for this trial. Existing container isolation is not a guarantee against kernel
exploits; keep runners dedicated to agent execution.

## 4. Establish private connectivity

Topology:

```text
Laptop: Paid + PostgreSQL + Temporal + workers + Qdrant
  |-- WireGuard + Docker mTLS --> Hetzner --> agent containers
  |-- WireGuard + Docker mTLS --> DigitalOcean --> agent containers

Agent containers --> permitted Paid callback / secrets-proxy endpoint
```

- [ ] Select two non-overlapping private tunnel ranges after checking laptop,
  devcontainer, Docker, LAN, and VPN routes.
- [ ] Generate a separate WireGuard key for each device.
- [ ] Configure the laptop to initiate connections to the runners' public UDP
  listeners. Use narrowly scoped peer addresses, not a default route.
- [ ] Where NAT requires it, configure persistent keepalive on the laptop side.
  WireGuard documents 25 seconds as a commonly useful interval.
- [ ] Verify reconnection after a laptop network change and runner restart.
- [ ] Verify runners cannot route through the laptop to each other or its LAN.

Do not forward a port on the home router or route the whole home network.
Private keys must remain outside source control with restrictive permissions.
Tunnel configuration commands depend on the laptop OS and devcontainer network
layout; determine those before applying host networking changes.

### When to use Tailscale instead

Use Tailscale if reliable direct connectivity would require broad forwarding
rules, fragile scripts, or repeated manual repairs. It provides end-to-end
encrypted WireGuard networking, including relayed connections, but adds an
external coordination dependency.

If selected, require MFA, restrict enrollment, configure an explicit least-access
policy, remove broad default access, and test denial paths. Keep Docker mTLS.
Neither VPN replaces application authentication or container isolation.

References: [WireGuard quickstart](https://www.wireguard.com/quickstart/),
[Tailscale encryption](https://tailscale.com/docs/concepts/tailscale-encryption).

## 5. Restrict management and callback access

- [ ] At each provider firewall, permit the WireGuard UDP listener. Restrict
  bootstrap SSH to the administrator's current public address, then close public
  SSH after tunnel administration works. Preserve provider console recovery.
- [ ] Configure host firewall rules as well. Account for Docker forwarding and
  published ports; do not assume a default host firewall filters all Docker traffic.
- [ ] Bind Docker's TCP listener to its tunnel address on port 2376.
- [ ] Require mutual TLS. Never enable unauthenticated TCP port 2375.
- [ ] Allow Docker management only from the laptop's tunnel address. Deny agent
  containers and other runners access to the management listener.
- [ ] Use separate CA and client identities per runner. Server certificate SANs
  must match the configured endpoints; never disable hostname verification.
- [ ] Store client private keys only on the control plane. Protect CA signing
  keys separately and record expiration and revocation/replacement procedures.
- [ ] Limit the laptop's tunnel exposure to the necessary Paid callback/proxy
  listener. Verify devcontainer forwarding does not expose other services.
- [ ] Keep PostgreSQL, Temporal, Qdrant, development consoles, and unrelated
  laptop services inaccessible from runners and the public internet.

Docker client credentials effectively grant root control of their runner.
Agents must never receive Docker credentials, Docker sockets, VPN keys, or
cloud provisioning tokens. Transport encryption does not authorize an agent
request: preserve Paid's container authentication and scoped secrets proxy.

If a single listener also serves the UI, do not describe it as proxy-only
isolation. Identify the reachable routes, apply suitable access restrictions,
and test them before accepting the boundary.

Reference: [Docker daemon access protection](https://docs.docker.com/engine/security/protect-access/).

## 6. Register runners in Paid

Use [Remote Docker Setup](remote-docker-setup.md) and Paid's existing host setup
flow for exact settings. Its NAS-specific installation steps need adapting for
Ubuntu; do not copy public-interface daemon binding examples unchanged.

- [ ] Register both remote hosts with stable, distinct identifiers.
- [ ] Configure multiple backends using Paid's supported host configuration.
  A single global remote endpoint alone cannot distinguish two trial hosts.
- [ ] Configure each host's authenticated Docker endpoint and callback URL.
- [ ] Set manual concurrency to one per runner; verify placement cannot silently
  fall back to the laptop or another provider.
- [ ] Configure required capacity and provisioning limits and model budgets.
- [ ] Build one agent image and record its immutable digest. Transfer it over
  SSH or use an existing private registry; no new registry service is required.
- [ ] Install the identical image on both hosts.
- [ ] Create and verify Paid's required `paid_agent` and `paid_internal` networks
  through the existing setup flow.
- [ ] Test callbacks from a disposable container on the restricted network.
- [ ] Preserve restricted egress, scoped credentials, resource limits, and cleanup.
- [ ] Verify agents cannot access cloud instance metadata or unrelated private
  networks. Required Paid callbacks are explicit exceptions.

The existing guide notes that a Docker-internal restricted network currently
blocks remote callbacks. Follow the supported network-policy implementation
and verify its actual restrictions; do not solve callback failure by granting
unrestricted agent networking.

Start with provider API access through Paid's secrets proxy. Test subscription
authentication separately. Leave live previews disabled until their ingress,
authentication, and private-network behavior have been checked independently.

## 7. Verify measurement coverage

- [ ] Confirm each attempt records provider, host, issue, PR, source revision,
  image digest, model/configuration, timestamps, outcome, retries, and model usage.
- [ ] Verify how run success and infrastructure failure are distinguished.
- [ ] Verify links from attempts to resulting PRs and merge outcomes.
- [ ] Identify missing evidence before writing instrumentation. Any substantive
  Paid change follows the owning LID design/spec/test procedure.
- [ ] Export a small sample and manually reconcile it to Paid and provider billing.
- [ ] Record setup and maintenance minutes for each provider.

Do not start the clock with unverified measurement coverage. Use simple private
CSV exports or existing Paid reports before adding a new reporting service.

## 8. Pass acceptance on both runners

For every check, record tested revision, environment, date, result, and evidence.
Mark unrun or unavailable checks explicitly. These are trial checks in the
available laptop/devcontainer environment, not evidence of a production deployment.

- [ ] Complete a real issue-to-PR run: clone, model access, tests, PR creation,
  credential cleanup, and workspace/container cleanup.
- [ ] Verify resource limits and controlled disk-pressure behavior preserve
  administrative access. Use disposable data and a bounded test.
- [ ] Confirm the public internet cannot access Docker, Paid infrastructure, or
  unintended published ports. Check IPv4 and IPv6 where enabled.
- [ ] Confirm Docker rejects absent certificates and the other runner's identity.
- [ ] From an agent container, confirm Docker management, instance metadata,
  unrelated laptop services, and the other runner are inaccessible.
- [ ] Confirm legitimate authenticated callbacks work and unauthenticated requests
  to protected container endpoints fail.
- [ ] Interrupt a tunnel during a disposable run. Record timeout, retry, recovery,
  terminal outcome, and orphan cleanup; do not assume automatic recovery.
- [ ] Restart Paid and reboot each runner separately during controlled tests.
  Check reconnection, duplicate execution, and abandoned resources.

Stop setup and correct any exposed management endpoint or failed isolation
check. The 30 measured days begin only when both hosts pass the same acceptance
checks and measurement coverage is verified.

## 9. Run the 30-day comparison

- [ ] Record the measurement start and end timestamps in UTC.
- [ ] Days 1–7: establish baseline delivery and benchmark behavior.
- [ ] Days 8–23: continue balanced assignments and repeated benchmarks.
- [ ] Days 24–30: repeat representative workloads and controlled recovery checks.
- [ ] Check spending, disk, failures, and unassigned work at least weekly.

### Real delivery work

Assign comparable issues to providers in advance, balancing repository and task
type. Keep model, prompts, tools, resource limits, review policy, and concurrency
consistent. Record difficulty estimates before outcomes are known. Log manual
reassignment and every cross-provider retry; never discard failed attempts.

Do not run competing agents against the same live issue just for comparison.
Preserve normal human review and merge policy. Review delay is separate from
execution time. Shared laptop outages are recorded as common control-plane
failures rather than attributed to a provider.

### Repeatable benchmarks

Choose a small fixed task set on disposable repository copies: dependency
installation, tests, and representative coding. Use identical source revisions
and image digests, record model settings, distinguish cold from warm caches,
and repeat across times of day. Treat LLM output as variable even with matching
settings. Keep benchmark spending and outcomes separate from delivery metrics.

## 10. Calculate results

| Metric | Definition |
| --- | --- |
| Infrastructure cost per successful run | Allocated runner cost, including failures and idle time, divided by successful runs |
| Cost per merged PR | Infrastructure and model cost attributed to all attempts for merged PRs, divided by merged PRs |
| Overall delivery efficiency | All delivery spending, including abandoned work, divided by merged PRs |
| Speed | Median and p95 queue and execution time, with sample counts |
| Reliability | Success rate, infrastructure failures, retries, disconnects, orphan resources |
| Operating effort | Setup and maintenance minutes per provider |
| Capacity | CPU, memory, disk, and transfer usage |

State the infrastructure allocation method before measurement. A simple initial
method allocates each provider's fixed runner charges by occupied execution time
between benchmarks and delivery, retaining all idle charges in those categories
proportionally. If there is no execution, report the cost without a unit rate.
For per-PR allocation, allocate delivery infrastructure by attributed attempt
duration. Shared control-plane costs are reported separately and treated equally.

Use actual billed charges, including IPs, backups, overages, and taxes where
applicable. Show model and infrastructure costs separately. If a model charge
cannot be attributed, report it as unallocated rather than silently omitting it.
For work spanning providers, retain both providers' attempt costs and identify
the crossover; report it separately from clean provider comparisons.

Report both actual two-server trial spending and a clearly labeled estimate of
each provider handling the full workload. Check capacity and throughput before
extrapolating; a lower observed bill alone does not establish a cheaper full-load
deployment. Never divide by zero; report no successful runs or no merged PRs.

## 11. Decide and close out

- [ ] Reconcile provider invoices and model charges against exported evidence.
- [ ] Report PRs awaiting review, failed/abandoned work, sample size, outages,
  configuration changes, and unmatched task difficulty.
- [ ] Compare candidates only after both meet security requirements.
- [ ] Choose the lowest-cost acceptable deployment considering speed,
  reliability, and maintenance effort. Call a small or imbalanced sample inconclusive.
- [ ] Preserve the chosen runner configuration and a short restore/rebuild guide.
- [ ] Export required artifacts and evidence before deleting resources.
- [ ] Disable unused hosts in Paid; revoke their Docker identities and VPN peers.
- [ ] Delete unwanted VMs, IPs, volumes, backups, snapshots, and temporary tokens.
  Stopping a VM must not be assumed to stop billing.
- [ ] Check the following invoice for residual resources and charges.

## Trial record template

```text
Start / end UTC:
Paid revision and uncommitted changes:
Agent image digest:
Laptop OS and devcontainer networking:
Connectivity choice and acceptance evidence location:
Hetzner plan / region / quote / host ID:
DigitalOcean plan / region / quote / host ID:
Spending ceiling and billing alerts:
Workload assignment and allocation method:
Measurement export location:
Acceptance results and missing capabilities:
Weekly spending / incidents / maintenance:
Final invoice totals / unit metrics / sample counts:
Decision and limitations:
Cleanup evidence:
```
