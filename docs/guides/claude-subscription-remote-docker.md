# Claude subscription runners on remote Docker

This guide covers using Claude Code subscription credentials with Paid's remote Docker backend, including the Hetzner trial setup.

## Prerequisites

- Paid configured for remote Docker with mTLS (see [Remote Docker Setup](remote-docker-setup.md))
- A Claude subscription runner selected in the agent workflow
- Operations > Runner Logins access to manage credentials
- `PAID_PROXY_EXTERNAL_URL` configured and reachable from remote containers (see `paid_internal` network requirements below)

## Managed Claude credentials

The standard path for Claude subscriptions on remote Docker uses **managed credentials**: OAuth flows that store tokens in Paid's database rather than host-side credential files.

### Setting up managed credentials

1. Open **Operations → Runner Logins → Claude Code**.
2. Click **Start Login** and follow the OAuth flow with your Claude account. Keep codes and tokens out of chat, issues, and logs.
3. Confirm the credential as **managed** in the credentials list. The credential is now stored in Paid's database and automatically refreshed.

Managed Claude credentials work on remote Docker without bind mounts because Paid writes them directly into the container at runtime.

### Verifying managed authentication

**Important:** A successful API-based agent run does not prove the subscription path was used. API-key fallback and proxy modes are distinct authentication mechanisms. To verify that Claude subscription authentication is actually active:

1. After a successful run with the Claude runner selected, check the agent run's diagnostics in the Paid UI.
2. Look for `authentication: managed` in the execution report. This confirms the OAuth flow was used.
3. A first successful run does not prove later renewal will work. If the credential expires between runs, later runs will fail even if the first one succeeded.

Credential refresh happens asynchronously during idle time and after every successful use. If you see `credential_expired` in the readiness layer diagnostics or in run logs, start a fresh login to renew the token.

## Network requirements for remote Docker

Remote Docker containers reach Paid's secrets proxy through `PAID_PROXY_EXTERNAL_URL`. Subscription auth uses that same path to validate tokens.

Confirm:

- `PAID_PROXY_EXTERNAL_URL` is set to a URL reachable from the remote host (usually the Paid control-plane host's Tailscale IP, with port 3000)
- The remote host's firewall allows egress to that URL and port
- The `paid_internal` network is created on the remote Docker daemon (created during Remote Docker Setup step 1)
- If using Tailscale, both the Paid host and remote host have stable Tailscale IPs and can reach each other

If the proxy is unreachable, runs are rejected with `remote_proxy_unreachable` before provisioning.

## mTLS and paid_internal network

The remote Docker connection uses client-certificate authentication (mTLS). The control plane's client certificate and CA bundle must match what the remote daemon expects.

- `REMOTE_DOCKER_CERT`: client certificate (PEM)
- `REMOTE_DOCKER_KEY`: client private key (PEM)
- `REMOTE_DOCKER_CA`: CA bundle the daemon uses to verify the client (PEM)

These are configured during Remote Docker Setup and do not change per credential type. Subscription auth uses the same mTLS connection; no additional certificate setup is needed.

The `paid_internal` network on the remote host must exist and must NOT be a Docker `--internal` network. Remote containers need egress to `PAID_PROXY_EXTERNAL_URL` for the callback. See [Remote Docker Setup § 1](remote-docker-setup.md#1-configure-the-qnap-docker-host) for the network creation command.

## Keeping API runner placement unchanged

If your workflow uses an API-key or proxy-mode runner for certain tasks, do not move those to the remote Docker host. The remote backend has specific eligibility constraints:

- Managed Claude credentials work on remote Docker ✓
- Host-side `.credentials.json` files do not work on remote Docker (no bind mounts) ✗
- API-key mode remains available via the proxy ✓

The scheduler's readiness layer will reject unsupported placements automatically with named reasons like `requires_host_bind_mount`. Use the rejection reason to decide whether to:

1. Add a managed Claude credential to unlock the same workflow on remote Docker
2. Keep the run on a host-capable backend (like local Docker)

## Troubleshooting

### Credential expired

Symptom: runs fail with `credential_expired` in diagnostics, but past runs succeeded.

**Cause:** OAuth tokens have a limited lifetime. Refresh happens asynchronously, but if the credential was last used long ago, the refresh window may have passed.

**Fix:** Start a fresh login in **Operations → Runner Logins → Claude Code** to renew the token. Old URLs and authorization codes belong to their original session and cannot be reused.

### Reconnect required

Symptom: the browser login flow starts but does not advance; no code appears.

**Cause:** The login session's internal state expired or the container crashed.

**Fix:** Click **Start a new login** to begin a fresh session.

### Readiness rejected with credential_refresh_failed

Symptom: runs are rejected and diagnostics show `credential_refresh_failed`.

**Cause:** The managed credential exists but the OAuth refresh call failed (network, provider rate limit, or account permission change).

**Fix:** Verify the credential in **Operations → Runner Logins** and check the OAuth status. If the credential is marked as expired or failed, start a fresh login to replace it.

### Remote proxy unreachable

Symptom: runs are rejected before provisioning with `remote_proxy_unreachable`.

**Cause:** The remote host cannot reach `PAID_PROXY_EXTERNAL_URL`.

**Fix:** Verify `PAID_PROXY_EXTERNAL_URL` is set, that it uses the Paid control-plane host's reachable IP (usually Tailscale), and that the remote host can ping or curl that address.

## Related documentation

- [Remote Docker Setup](remote-docker-setup.md) — full setup walkthrough for QNAP NAS + Tailscale
- [Subscription Runner Auth intent](../intent/subscription-runner-auth/subscription-runner-auth-design.md) — token lifecycle, refresh strategy, and managed credential architecture
- [Container Runtime intent](../intent/container-runtime/container-runtime-design.md) — provisioning, eligibility constraints, and runner selection
- [Claude managed login guide](claude-managed-login.md) — browser OAuth flow walkthrough
