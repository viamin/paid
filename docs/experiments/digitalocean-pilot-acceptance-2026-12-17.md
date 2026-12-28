# DigitalOcean pilot acceptance — December 17, 2026

## Outcome and environment

DigitalOcean setup and the first actual API review passed. The comparison of cost
per merged PR remains open. Paid's control plane is the Mac devcontainer, its only
operating environment; no production control-plane deployment exists.

The pilot used Ubuntu 24.04 amd64 on a Frankfurt Basic Regular droplet with
4 vCPU, 8 GiB RAM and 160 GB disk. Checkout confirmed $48/month. Docker Engine
29.10.1 matched Hetzner. The agent image matched Hetzner exactly:
`sha256:bea0628d763871ce7124267aab94e3968212cb27cb51a51b7df2fafa4ad8fd50`.

Paid workers were refreshed through the native both-role admission protocol and
reported revision `9f39409c1901a3b260ece57b7826e3cabdbc6615`, with all three
backends registered. Later unrelated working-tree changes are not included in
that revision claim. DigitalOcean concurrency is one, fallback is disabled and
the API default remains Hetzner. This was an explicitly selected pilot, not a
change of default provider.

## Access, recovery and setup acceptance

- Ordinary OpenSSH over Tailscale works after reboot; root SSH and password
  authentication are disabled. Provider-console recovery remains available.
- The provider firewall has no inbound rules. Tailnet grants permit Mac to runner
  TCP 22/2376 and runner to Mac TCP 443. Runner-to-runner access and laptop
  SSH, Rails and PostgreSQL access are excluded.
- Docker listens on its Unix socket and private tailnet mTLS endpoint. A request
  without a client certificate was rejected. No unauthenticated TCP listener was
  introduced.
- Callback checks returned `/up` 200, unauthenticated credential proxy 401, and
  unrelated web/login routes 404. Docker and Tailscale survived reboot.
- The encrypted CA private key remains outside the repository. Server private
  key generation stayed on the runner. The user verified the credential backup's
  five SHA-256 entries on the Mac and confirmed FileVault is enabled.
- Client/server leaf certificates expire February 14, 2027; the CA expires
  March 16, 2027. Renew before expiration; retain private recovery material.

## Actual task and cleanup

Agent run **36439** reviewed [PR #6407](https://github.com/viamin/paid/pull/6407)
using runner 8, OpenCode MiniMax API, with strict selected-only routing and an
explicit DigitalOcean host. The user approved replacing the original rate-limited
GLM selection for this task only; the GLM limit and other queued tasks were
unchanged. Normal authorization, runner preflight, budgets and queue admission
passed.

| Observation | Result (UTC) |
| --- | --- |
| Execution started | 2026-12-17 19:53:33.731626 |
| Completed | 2026-12-17 20:09:52.431641 |
| Recorded execution duration | 978 seconds (16m18s) |
| Published review | [6399278009](https://github.com/viamin/paid/pull/6407#pullrequestreview-6399278009) |
| Review output | Four inline findings; contentful summary |
| Reviewed/current head | `b84d198f20d876c4a29e0fd68b574dfdda979383` |
| Execution resource | 18348, DigitalOcean, cleaned |
| Agent container | Absent after cleanup |

PostgreSQL and Redis service containers were retained for reuse. Their retention
is intentional and must be included in host-level cost allocation. Temporary
image-transfer containers were removed. An inherited manual-operator lock from
the detached supervisor was separately recovered and the canonical operator
mutex verified free; subsequent launch commands close the lock descriptor.

## Accounting findings

Execution usage **20872** recorded the correct backend, container identity,
provisioning time, termination time and **1,187-second resource lifetime**. This
includes setup and teardown, unlike the 978-second execution duration.

The admission rate snapshot was **zero**, so the stored infrastructure cost is
zero. This means an unset rate, not free infrastructure. Historical snapshots
were preserved. Current rate configuration accepts integer cents per hour;
DigitalOcean's advertised $0.07143/hour cannot be represented exactly by that
setting. Do not silently round it and label the result an exact provider charge.

The [DigitalOcean pricing page](https://www.digitalocean.com/pricing/droplets)
quotes $48/month and $0.07143/hour for this size. Applying that hourly quote to
1,187 seconds gives about **$0.02355** of host time. This is an illustrative busy
interval, not a reconciled invoice, incremental container charge or cost per PR.
Do not charge the entire host rate to every overlapping run. Idle time and
retained services still consume paid host time.

No normalized coding token usage was recorded. The installed agent-harness
OpenCode provider uses text output and inherits the base response parser, which
does not populate tokens. Recent MiniMax runs on other backends show the same
gap; it is not specific to DigitalOcean. Missing token usage and zero stored
model cost must be treated as **unknown**, not zero consumption. Provider-specific
CLI telemetry belongs in agent-harness; do not add Paid-side output parsing or
invent token counts. Model billing-plan and invoice allocation also need to be
verified before claiming actual LLM cost.

## Remaining comparison gates

1. Add and validate normalized OpenCode usage upstream, then adopt the qualified
   dependency through Paid's normal pin workflow. Preserve unknown usage when
   the CLI omits it and avoid double-counting proxy usage.
2. Choose a documented infrastructure allocation method using provider invoices
   and full observation windows, including idle time, retries and failed runs.
   Record local incremental cost and any separate hardware/TCO estimate.
3. Run matched cohorts on local, Hetzner and DigitalOcean using the same model,
   image, budgets, task mix and concurrency. Record both successful reviews and
   accepted/merged PR outcomes; a completed review is not a merged PR.
4. Publish elapsed time, success rate and total allocated cost per accepted PR,
   with sample size and observation-window boundaries. One successful DO review
   establishes operability, not a pricing winner.

Codex subscription runners on Hetzner remain a separate acceptance task. This
record makes no new subscription-authentication or Codex execution claim.

## Evidence retention

Private setup receipts are retained under
`.git/digitalocean-pilot-setup/`: `setup-acceptance.json`, `runtime-adoption.json`,
`pilot-final-status.json`, `accounting-inventory.json` and
`operator-lock-recovery.json`. These local receipts are not committed, and their
presence is not a substitute for the linked GitHub review. Private addresses,
credentials, raw prompts and environment files are deliberately excluded here.
