# Claude subscription runners on remote Docker

This guide covers using Claude Code subscription credentials with Paid's remote Docker backend.

## Prerequisites

- Paid configured for remote Docker with mTLS (see [Remote Docker Setup](remote-docker-setup.md))
- A Claude subscription runner selected in the agent workflow
- Operations → Runner Logins access to manage credentials
- `PAID_PROXY_EXTERNAL_URL` configured and reachable from remote containers (see `paid_internal` network requirements below)

## Managed Claude credentials

The standard path for Claude subscriptions on remote Docker uses **managed credentials**: OAuth flows that store tokens in Paid's database rather than host-side credential files.

### Setting up managed credentials

1. Open **Operations → Runner Logins → Claude Code**.
2. Click **Start Login** and follow the OAuth flow with your Claude account. Keep codes and tokens out of chat, issues, and logs.
3. Confirm the credential as **managed** in the credentials list. The credential is now stored in Paid's database.

Managed Claude credentials work on remote Docker without bind mounts because Paid writes them directly into the container at runtime.

### Verifying managed authentication

**Important:** A successful API-based agent run does not prove the subscription path was used. API-key fallback and proxy modes are distinct authentication mechanisms. To verify that Claude subscription authentication is actually active:

1. Open **Operations → Runners** and use **Test Runner** for the Claude Code runner.
2. Confirm the result reports **managed credential** as the authentication source. This establishes only that the smoke test materialized a managed credential: the report is a source category plus standalone-readiness, and it does not identify which credential was selected. If the account holds multiple managed Claude credentials (for example a setup token alongside the credential just captured), the test may have materialized a different record, so a passing result does not confirm the login you just completed.
3. To verify the specific captured credential, revoke the other managed records in **Operations → Runner Logins** so the new credential is the only candidate, then retest. A trial subscription run on the remote host is the separate end-to-end acceptance step for remote operation.
4. A successful test does not prove the credential stays usable: if the stored access token expires between runs, later runs fail even though the earlier one succeeded.

Paid does not renew this managed credential for you. The Runner Logins credential is materialized into the container exactly as stored; the keep-warm refresh exchange only maintains host-forwarded `.credentials.json` files. When you see `credential_expired` in the readiness layer diagnostics or in run logs, start a fresh login to capture a new token. Renewal of the stored managed credential is tracked by [#5931](https://github.com/viamin/paid/issues/5931).

## Network requirements for remote Docker

Remote Docker containers reach Paid's secrets proxy through `PAID_PROXY_EXTERNAL_URL`. Subscription runs materialize their credential into the container and reach the provider directly over `paid_internal`, but the proxy callback URL still has to be configured for the remote host.

Confirm:

- `PAID_PROXY_EXTERNAL_URL` is set to a URL reachable from the remote host (usually the Paid control-plane host's Tailscale IP, with port 3000)
- The remote host's firewall allows egress to that URL and port
- The `paid_internal` network is created on the remote Docker daemon (created during Remote Docker Setup step 1)
- If using Tailscale, both the Paid host and remote host have stable Tailscale IPs and can reach each other
- In `CONTAINER_BACKEND=multi` setups, each remote host can set its own callback URL through `PAID_PROXY_EXTERNAL_URL_<HOST>`

The readiness layer checks the proxy callback URL's configuration only. A missing or malformed `PAID_PROXY_EXTERNAL_URL` (or its per-host override) fails the run at provisioning time with a proxy URL configuration error; the `remote_proxy_unreachable` reason applies to API-key/proxy auth sources, not to Claude subscription runs. A well-formed URL that the remote host cannot reach still passes readiness and fails at runtime, when the container calls back into the proxy.

## mTLS and paid_internal network

The remote Docker connection uses client-certificate authentication (mTLS). The control plane's client certificate must be signed by the CA the remote daemon trusts (the daemon's own `--tlscacert`); `REMOTE_DOCKER_CA` is a separate trust anchor, described below.

- `REMOTE_DOCKER_CERT`: client certificate (PEM)
- `REMOTE_DOCKER_KEY`: client private key (PEM)
- `REMOTE_DOCKER_CA`: CA bundle the control plane uses to verify the remote daemon's server certificate (PEM)

These are configured during Remote Docker Setup and do not change per credential type. Subscription auth uses the same mTLS connection; no additional certificate setup is needed.

The `paid_internal` network on the remote host must exist and must NOT be a Docker `--internal` network. Subscription runs need that network's unrestricted egress to reach the provider directly, and proxy-mode containers need egress to `PAID_PROXY_EXTERNAL_URL` for the callback. See [Remote Docker Setup § 1](remote-docker-setup.md#1-configure-the-qnap-docker-host) for the network creation command.

## Runner placement rules on remote Docker

Subscription runners do not all have the same placement rules on remote Docker, so check the runner's auth source before moving a run:

- Managed Claude credentials work on remote Docker ✓
- Host-side `.credentials.json` files do not work on remote Docker (no bind mounts) ✗
- API-key/proxy mode stays available through the proxy ✓

The scheduler's readiness layer will reject unsupported placements automatically with named reasons like `requires_host_bind_mount`. Use the rejection reason to decide whether to:

1. Add a managed Claude credential to unlock the same workflow on remote Docker
2. Keep the run on a host-capable backend (like local Docker)

## Troubleshooting

### Credential expired

Symptom: runs fail with `credential_expired` in diagnostics, but past runs succeeded.

**Cause:** The captured native Claude access token has a limited lifetime. Paid does not renew the managed credential captured through Runner Logins — the keep-warm refresh exchange only maintains host-forwarded `.credentials.json` files — so a managed credential that expires between runs stays expired until an operator logs in again.

**Fix:** Start a fresh login in **Operations → Runner Logins → Claude Code** to capture a new token. Old URLs and authorization codes belong to their original session and cannot be reused. Automatic renewal of the managed credential is tracked by [#5931](https://github.com/viamin/paid/issues/5931).

### Reconnect required

Symptom: the browser login flow starts but does not advance; no code appears.

**Cause:** The login session's internal state expired or the container crashed.

**Fix:** Click **Start a new login** to begin a fresh session.

### Readiness rejected with credential_refresh_failed

Symptom: runs are rejected and diagnostics show `credential_refresh_failed`.

**Cause:** The runner's provider renews its managed credential with a refresh exchange before the run, and that exchange failed (network, provider rate limit, or account permission change). The Claude managed path runs no refresh exchange, so a Claude credential that cannot authenticate is reported as `credential_expired` instead.

**Fix:** Verify the credential in **Operations → Runner Logins** and check the OAuth status. If the credential is marked as expired or failed, start a fresh login to replace it.

### Proxy callback failures

Symptom: the run fails at provisioning with a proxy URL configuration error, or the container starts and then cannot reach the proxy.

**Cause:** The proxy callback URL is missing, malformed, or unreachable from the remote host. A missing or malformed `PAID_PROXY_EXTERNAL_URL` (or its per-host override) fails the run at provisioning time, when the run's egress destinations are resolved. A well-formed URL that the remote host cannot reach starts the run, which then fails at runtime when the container calls back into the proxy. Neither failure is the `remote_proxy_unreachable` rejection: that reason applies to API-key/proxy auth sources (currently Codex) on a Docker host whose `paid_agent` network check is not ready, and Claude subscription runs never produce it.

**Fix:** Verify `PAID_PROXY_EXTERNAL_URL` (or `PAID_PROXY_EXTERNAL_URL_<HOST>`) is set, that it includes a scheme and host, that its port is between 1 and 65535, and that it points at the Paid control-plane host's reachable IP (usually Tailscale). If the URL is valid but the remote host still cannot reach it, check the remote host's firewall and routing to that address.

## Related documentation

- [Remote Docker Setup](remote-docker-setup.md) — full setup walkthrough for QNAP NAS + Tailscale
- [Subscription Runner Auth intent](../intent/subscription-runner-auth/subscription-runner-auth-design.md) — token lifecycle, refresh strategy, and managed credential architecture
- [OAuth renewal coverage audit](../intent/subscription-runner-auth/oauth-renewal-coverage-audit-2026-12-01.md) — which credentials Paid can renew unattended, and which need a fresh login
- [Container Runtime intent](../intent/container-runtime/container-runtime-design.md) — provisioning, eligibility constraints, and runner selection
- [Claude managed login guide](claude-managed-login.md) — browser OAuth flow walkthrough
