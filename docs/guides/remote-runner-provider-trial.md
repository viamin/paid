# Remote runner provider trial

Status: Hetzner and DigitalOcean have completed real API agent runs. DigitalOcean
setup and its first contentful review were accepted on December 17; see the
[DigitalOcean acceptance record](../experiments/digitalocean-pilot-acceptance-2026-12-17.md).
The 30-day cost comparison has **not started**. Paid still runs in a development container on a Mac. There is no
production control-plane deployment. See the [acceptance record](../experiments/remote-runner-trial-acceptance-2026-11-29.md)
for evidence and remaining gates.

Work through each numbered step separately. Confirm its result before continuing.
Commands use placeholders: replace `<runner-ip>`, `<mac-ip>`, and `<paid-host>`
with this trial's Tailscale addresses and HTTPS hostname. Keep actual inventory,
credentials, and `.env` files private.

## Plans and comparison

Start with one runner per provider, with one agent run at a time. Keep the laptop
as control plane and its existing local runner as default. Explicitly select the
trial host for test runs; disable host fallback so failures cannot become local
runs and invalidate the comparison.

| Provider | Trial plan | Walkthrough quote, November 2026 |
| --- | --- | --- |
| Hetzner | CPX32, 4 vCPU, 8 GB RAM, 160 GB SSD, Helsinki | $35.49/month; confirm whether IPv4 is additional |
| DigitalOcean | Basic Regular, 4 vCPU, 8 GiB RAM, 160 GB SSD | $48/month confirmed at checkout December 17, 2026 |

The smaller Hetzner CX23 offered 2 vCPU and 4 GB for $6.49/month; it was not
selected because the agent and test services share memory. CX33 was unavailable.
These are dated observations, not current offers. Record checkout currency,
taxes, included transfer, IPv4, disk, backups, and hourly/monthly caps before
creating either server. Use equivalent amd64 Ubuntu 24.04 hosts and record region
and latency. DigitalOcean setup is accepted; invoice reconciliation and a matched
comparison window remain outstanding.

## 1. Establish the private network — Mac and provider consoles

1. Create a dedicated Tailscale account/tailnet with MFA on its identity provider.
   Use the same trial tailnet for both providers. Do not enable subnet routes,
   exit nodes, or Funnel. Tailscale is the chosen simplification over maintaining
   WireGuard routing and keys ourselves; Wireshark is a packet analyzer, not a VPN.
2. Remove the default allow-all grant in the policy form. Confirm no grants remain,
   then add only these grants as the machines become available:

   | Source | Destination | Allowed traffic |
   | --- | --- | --- |
   | Mac | Each runner | TCP 22 and 2376 |
   | Each runner | Mac | TCP 443 |

   Do not grant runner-to-runner access or broad access to the laptop. Review the
   [Tailscale grants documentation](https://tailscale.com/docs/features/access-control/grants).
3. Connect the Mac to this tailnet. The walkthrough uses the Mac app because the
   development container has neither a TUN device nor network administration
   capability. Do not grant the container extra host privileges to avoid this.
   Existing access to another tailnet through a LAN gateway is separate.
4. On the Mac, create a dedicated SSH key if needed:

   ```sh
   ssh-keygen -t ed25519 -f "$HOME/.ssh/id_ed25519_paid_runners"
   ```

   Upload only its `.pub` file to the provider. Store its passphrase in a password
   manager. Never upload the private key.
5. Create the server and provider firewall. Temporarily permit SSH only from your
   current administrative public IP for bootstrap. Attach the firewall to the
   server; a saved but unattached firewall protects nothing. Leave outbound traffic
   available for installation and Tailscale. Do not publish Docker, Rails, or DB ports.

## 2. Bootstrap administration — runner shell

1. Compare the SSH host fingerprint with the provider's independent console before
   accepting it. Connect from the Mac using the dedicated identity:

   ```sh
   ssh -o IdentitiesOnly=yes -i "$HOME/.ssh/id_ed25519_paid_runners" root@<public-ip>
   ```

   `IdentitiesOnly` avoids “Too many authentication failures” from an agent offering
   unrelated keys. A fingerprint accepted before verification must still be checked.
2. Install OS security updates. Create `paid-admin`, install the public SSH key in
   its `~/.ssh/authorized_keys`, and grant sudo. Verify a fresh login and `sudo whoami`
   before disabling root login. Keep the original session until that succeeds.
3. Disable root SSH, passwords, and keyboard-interactive authentication using an
   early SSH drop-in. Run `sudo sshd -t` before restarting SSH, then check effective
   settings with `sudo sshd -T`. Confirm `permitrootlogin no`,
   `passwordauthentication no`, `kbdinteractiveauthentication no`, and
   `pubkeyauthentication yes`. Prove another fresh admin login.
4. Install Tailscale using its official Linux instructions and enroll the runner.
   Record its tailnet IP privately. Enable DNS acceptance:

   ```sh
   sudo tailscale set --accept-dns=true
   ```
5. Add the narrow grants from step 1. Prove SSH works to the tailnet IP. Then remove
   **all inbound rules** from the attached provider firewall and prove tailnet SSH
   still works. Close the old root session. Retain provider console recovery access.

## 3. Install Docker and establish mTLS — runner and devcontainer

1. Install Docker Engine from the official Ubuntu repository. Record the exact
   package version and install the same version on both trial hosts. The walkthrough
   verified Docker 29.10.1 with `sudo docker version` and a disposable `hello-world`.
   Consult [Docker remote access](https://docs.docker.com/engine/daemon/remote-access/)
   and [TLS protection](https://docs.docker.com/engine/security/protect-access/).
2. In the **Paid devcontainer**, create a private credentials directory outside the
   repository, for example `$HOME/.local/share/paid/runner-tls/hetzner`, mode 700.
   The Rails devcontainer mounts `runner-tls` as a named volume. Before the first
   rebuild with this mount, preserve existing certificates in the volume or
   reinstall them from the trusted client bundle afterward. Keep private keys
   at mode 600. Removing the volume removes the runtime credentials.
   Create a dedicated CA with an encrypted private key and short-lived certificates.
   Keep the CA passphrase in a password manager. Repeated CA passphrase prompts use
   the same passphrase. The worker's client leaf key must be usable unattended and
   protected with mode 600; it must not be the CA key.
3. Generate the server key and CSR on the **runner**. Sign the CSR with the CA in
   the devcontainer. Include the runner's tailnet IP in the server certificate SAN,
   `serverAuth` extended usage, and `clientAuth` for the separate client certificate.
   The walkthrough used a 90-day CA and 60-day leaves; record expiration and schedule
   renewal before those dates. Follow Docker's certificate commands in the linked
   TLS guide rather than improvising certificate extensions.
4. Install only `ca.pem`, `server-cert.pem`, and `server-key.pem` on the runner under
   `/etc/docker/tls`. Keep the server key root-owned, mode 600. Keep the CA private
   key off the runner and out of Paid's uploaded client bundle.
5. Inspect existing Docker systemd units and `/etc/docker/daemon.json`. Merge rather
   than overwrite existing settings. Set TLS verification and certificate paths in
   the JSON configuration. Set container DNS to `100.100.100.100`: host MagicDNS
   worked in the walkthrough while default container DNS did not.
6. If the packaged unit uses `-H fd://`, retain it and add only
   `-H tcp://<runner-ip>:2376` through a systemd override. Add ordering after
   `tailscaled.service`. Do not also put `hosts` in daemon.json: duplicate host
   configuration prevents startup. Never bind unauthenticated port 2375 or a
   wildcard address.

   Merge these keys into `/etc/docker/daemon.json`:

   ```json
   {
     "tlsverify": true,
     "tlscacert": "/etc/docker/tls/ca.pem",
     "tlscert": "/etc/docker/tls/server-cert.pem",
     "tlskey": "/etc/docker/tls/server-key.pem",
     "dns": ["100.100.100.100"]
   }
   ```

   For the Ubuntu package used in the walkthrough, the override was
   `/etc/systemd/system/docker.service.d/paid-remote.conf`:

   ```ini
   [Unit]
   Wants=tailscaled.service
   After=tailscaled.service

   [Service]
   ExecStart=
   ExecStart=/usr/bin/dockerd -H fd:// -H tcp://<runner-ip>:2376 --containerd=/run/containerd/containerd.sock
   ```

   Compare with your installed unit before using it. Validate with:

   ```sh
   sudo dockerd --validate --config-file=/etc/docker/daemon.json
   sudo systemctl daemon-reload
   sudo systemctl restart docker
   sudo ss -lntp 'sport = :2376'
   ```

   The listener must show only the tailnet IP. Preserve the local Unix socket for
   administration. Reboot and repeat the checks before unattended use.
7. From the **actual Paid devcontainer**, verify `/_ping` with CA, client cert, and
   client key returns `OK`, and `docker --tlsverify ... version` reports the remote
   server. Repeat without the client certificate: TLS must reject it. Check the
   CA identity/SAN rather than using `curl -k`.

   Example authenticated probe from the devcontainer:

   ```sh
   trial_tls_dir="$HOME/.local/share/paid/runner-tls/hetzner"
   curl --fail --show-error --connect-timeout 10 --max-time 20 \
     --cacert "$trial_tls_dir/ca.pem" \
     --cert "$trial_tls_dir/client-cert.pem" \
     --key "$trial_tls_dir/client-key.pem" \
     https://<runner-ip>:2376/_ping
   ```

8. Back up credentials outside the disposable devcontainer, to encrypted Mac storage
   or an encrypted backup. Verify FileVault and permissions. Test restoration before
   rebuilding the container. These files are not automatically persistent. Never
   commit certificates, keys, tokens, `.env`, or backup archives.

Docker client credentials grant administrative control of the runner. Network
restrictions and mTLS are both required; neither makes a stolen client key harmless.

## 4. Publish only the callback — Mac, then runner

1. Verify control-plane port publication on the Mac: Rails, PostgreSQL, Redis,
   and administration interfaces should be bound to loopback unless a separate
   access policy requires otherwise. Tailnet deny rules alone do not establish
   LAN isolation. Do not publish these services to the Internet.
   In the Mac Tailscale console enable HTTPS certificates. The Mac CLI may require
   its full app path. Publish exactly these paths:

   ```sh
   /Applications/Tailscale.app/Contents/MacOS/Tailscale serve \
     --bg --https=443 --set-path=/api/proxy/ http://127.0.0.1:3000/api/proxy/
   /Applications/Tailscale.app/Contents/MacOS/Tailscale serve \
     --bg --https=443 --set-path=/up http://127.0.0.1:3000/up
   /Applications/Tailscale.app/Contents/MacOS/Tailscale serve status
   ```

   Confirm the result says **tailnet only**. Do not expose `/` or enable Funnel.
   See [Serve's reference](https://tailscale.com/docs/reference/tailscale-cli/serve).
2. In the ignored Paid `.env`, add the exact Serve hostname to
   `RAILS_DEVELOPMENT_HOSTS`. Restart the application so the environment reloads.
   `bin/setup` eventually starts the development processes; editing `.env` does not
   update already-running workers. A 403 page saying “Blocked hosts” indicates this
   allowlist, not a credential failure.
3. From the runner, require `/up` HTTP 200, `/` and `/users/sign_in` HTTP 404, and
   `/api/proxy/git-credentials` HTTP 401 without credentials. A successful health
   endpoint is not proof that the authenticated proxy works.
4. Repeat `/up` from a disposable Docker container with dropped capabilities and
   `no-new-privileges`. If DNS fails, compare with `--dns=100.100.100.100`, then verify
   the daemon's merged DNS configuration fixes a new container without that flag.
5. From the runner, prove laptop TCP 22, 3000, and 5432 cannot be reached. The narrow
   grant still allows port 443, so the path-scoped Serve configuration matters.

## 5. Configure Paid — browser and devcontainer

1. Open **Operations → Docker hosts**, create a disabled remote host with a stable
   identifier such as `hetzner-trial`, concurrency limit 1, and fallback disabled.
   Set its endpoint to `tcp://<runner-ip>:2376`. Open **Setup guide**.
2. Upload the CA certificate, client certificate, and client private key into the
   labeled fields. Leave the optional CA private key empty. This preserves offline
   signing. Server certificate installation is manual; after installing it, use
   **Mark server install complete**. Do not regenerate unrelated certificates.
3. Test TLS. Explicitly authorize creation of `paid_agent` and `paid_internal`, then
   verify both. Repeated creation should verify an existing compatible network.
   `paid_agent` must not be Docker `--internal` on the remote host: callbacks need
   routing. Restricted agent egress is enforced by Paid's runtime firewall, not by
   the network's name. Never remove an in-use network to silence a setup error.
4. Build the agent image on the remote amd64 daemon. Use a clean staging context
   containing only required build inputs, not the dirty checkout or secrets. The
   walkthrough needed `docker/agent`, `docs/lid`, `bin/coherence-check.mjs`,
   `scripts/build-agent-image.sh`, `scripts/extract-runner-install-contract.rb`,
   `scripts/lib/install_contract_helpers.rb`, and `Gemfile.lock`.
   Run the repository build script against the TLS daemon with
   `DOCKER_DEFAULT_PLATFORM=linux/amd64`, `BUILDX_BUILDER=default`, `IMAGE_TAG=trial`,
   and `PUSH=false`; clear a conflicting `DOCKER_CONTEXT`. Review current build
   dependencies before copying. The resulting image was approximately 12 GB.
5. Inspect the image architecture and ID on the remote host. The Setup **Image tag**
   selects the probe image; runtime image resolution can still choose
   `paid-agent:latest` or a profile-specific tag. Make every required runtime tag
   reference the verified image on that daemon. Do not assume the UI changes runtime
   resolution or copy an arm64 Mac image onto an amd64 host.
6. Set the setup callback to the HTTPS base URL. Its health helper probes `/up`;
   an explicit health path such as `/health/services` is preserved. The runtime
   `proxy_external_url` must be the base URL without a health or `/api/proxy` suffix.
   Test callback reachability and the disposable dry run. Feedback appears beside
   the action controls. A dry run verifies provisioning, not a complete agent task.
7. Configure the runtime registry in the ignored `.env` as well as the UI record.
   Use `CONTAINER_BACKEND=multi` and a `CONTAINER_BACKENDS_CONFIG` JSON object with:
   default host `local`, global fallback `disabled`, the existing local backend,
   and the remote backend's matching identifier, TLS file paths, base proxy URL,
   `fallback_enabled:false`, and `concurrency.max_concurrent_runs:1`.
   The UI inventory alone does not register an executable backend.

   Example `.env` shape (replace placeholders and verify the paths exist inside
   the running worker container):

   ```dotenv
   CONTAINER_BACKEND=multi
   CONTAINER_BACKENDS_CONFIG='{"default_host":"local","fallback":"disabled","hosts":{"local":{"type":"local","fallback_enabled":false},"hetzner-trial":{"type":"remote","host":"tcp://<runner-ip>:2376","proxy_external_url":"https://<paid-host>","fallback_enabled":false,"concurrency":{"max_concurrent_runs":1},"tls":{"client_cert":"/home/vscode/.local/share/paid/runner-tls/hetzner/client-cert.pem","client_key":"/home/vscode/.local/share/paid/runner-tls/hetzner/client-key.pem","ca_file":"/home/vscode/.local/share/paid/runner-tls/hetzner/ca.pem"}}}}'
   ```

   Check what the application loaded without printing credential contents:

   ```sh
   overmind run bin/rails runner 'registry = Containers.host_registry; puts "Default: #{registry.default_host}"; puts "Hosts: #{registry.hosts.map(&:identifier).join(", ")}"'
   ```

8. Snapshot unfinished run IDs/statuses before interrupting workers. Coordinate the
   interruption, restart with `SKIP_DEV_CLEANUP=1 bin/dev --detach` where appropriate,
   verify `overmind status`, `/up`, the loaded registry in the worker environment,
   and compare the snapshot. Do not bypass budgets, concurrency, readiness, or
   eligibility checks. Enable the trial host only after verification.

## 6. Acceptance runs before the month starts

1. Select the next eligible, unclaimed queue item through the normal application
   path. Record the source item and new run. Avoid duplicate concurrent work.
2. First use OpenCode, provider `zai_coding`, model `glm-5.3`, with the z.ai coding
   key. Select only that runner and explicitly place the run on the trial host.
   API transport does not imply usage-based billing: allocate a flat coding-plan
   subscription separately from any metered API charges.
3. Verify actual agent placement, runner/model, image ID, no fallback, no published
   ports, service DNS, and a real database query. Shared PostgreSQL/Redis test
   services must be on the same remote host. Paid creates host-scoped runtimes;
   the laptop's control-plane database remains local. Do not reuse endpoints for
   local service containers. Never copy connection strings into public evidence.
4. Confirm unrelated subscription credentials are absent in the API agent. Verify
   proxy authentication, approved egress, blocked laptop services, cloud metadata,
   and cross-run/lateral boundaries using the real runtime policy. Setup probes
   alone do not establish these isolation properties.
5. Follow the run to completion and a PR, then verify cleanup and reference counting
   with overlapping service consumers. Removing a project association must not stop
   a service while a run still references it. Changed service definitions require
   draining the affected host runtime before recreation; do not overwrite active
   shared state.
6. Test retry behavior: explicit placement and selected-only routing should persist.
   The retry form allows an intentional host/runner change and clearing the pin.
   A missing selected runner must fail clearly, without selecting a default.
   Verify the pin also applies to text assessments; configured fallbacks and
   explicit overrides must not change a selected-only run’s runner.
7. Test OpenAI Codex CLI subscription authentication separately **only after its
   remote credential refresh/rotation acceptance gate passes**. Remote placement
   of managed native-file credentials is enabled, while host-forwarded Codex auth
   remains host-path-bound. Unattended renewal across actual access-token expiry
   is still unproven, so verify exclusive leases, refresh, timeout/error harvest,
   revocation, and recovery before relying on it. See the
   [Codex remote pilot acceptance](../experiments/codex-remote-pilot-acceptance-2026-12-17.md).
8. Repeat the same setup and acceptance on DigitalOcean. Recheck both hosts after
   reboot, worker restart, and restored client credentials. Start the 30-day clock
   only when both providers meet the same acceptance bar.

The initial Hetzner run reached remote PostgreSQL but failed because `/workspace`
was classified as a host bind mount. Retry **32658** later completed its OpenCode
GLM-5.3 coding step on Hetzner and pushed its commit. After the text-assessment
correction and measured timeout budget were installed, normal bounded recovery
accepted the assessment and created [draft PR #5909](https://github.com/viamin/paid/pull/5909).
Its head matched the pushed commit, the recovery workflow completed, and its
remote container was removed. The assessment retained three remaining gaps;
the source issue and PR merge are not complete.

A full diagnostic assessment required 345 seconds; the successful live activity
required 292 seconds. New source-closure commands allow 420 seconds for the
primary within a 480-second shared request budget and a 540-second activity
deadline. Keep the tested agent-harness correction pinned until a containing
release is adopted: it makes OpenCode honor text-only requests and avoids an
extra title-generation call. The reviewed compatibility pin is
`5d17cb49f4e4a44d5dfeaec74d040b333b9aadfb` (harness 0.46.3, OpenCode 1.19.5).
Text requests use a fresh private agent and enforced inline configuration, ignore
project configuration, and reject session/attach/command flags. Supply custom
provider definitions through runtime metadata. Prompts are positional arguments,
including text beginning with a dash. Exit code 0 without valid assessment text still
fails the gate. Preserve pushed work and use normal bounded recovery rather than
resetting counters or rerunning coding blindly.

Next, complete the real runtime network-isolation checks and review the draft
PR. Remote Codex refresh/rotation acceptance, merged-PR measurement, and the
month-long comparison remain open, as do the DigitalOcean accounting gaps: its
admission rate is unset and OpenCode usage telemetry is missing, with upstream
follow-up in viamin/agent-harness#632.

### Native subscription login checks

A working devcontainer login does not verify Paid's managed login flow. For
Claude Code, use Operations → Runner Logins → Claude Code, click **Open Claude
sign-in**, and submit the returned code through Paid. **Copy URL** is available
when a different browser is needed. After submitting the code, Paid shows confirmation progress and automatically
returns to Credentials or the originating page on completion. Confirm the stored
managed credential before testing managed authentication. Never paste the code into an
issue or an acceptance report. If a session failed before installing a login fix,
start a fresh session; its live process and OAuth state cannot be reused.

The browser flow requires an upgraded two-way Docker exec stream. Its finite
session deadline and final exit status must cover code submission and credential
capture. Native Claude expiry uses milliseconds and must be interpreted correctly
before the captured credential is classified or refreshed.

Credential capture is not an execution test. The agent container must own its
private `.claude` directory (mode `0700`), and a failed credential-file write must
stop provisioning. Upgrade the provisioning fix and safely reload the agent
worker before testing a newly captured credential; do not repair a running
container manually or record credential contents. The first managed remote trial
failed before model execution; the ownership/write-status correction is tracked
in #5912. A later trial authenticated and completed coding, then failed during
closeout assessment. Full workflow completion remains required.

If coding succeeds but closeout reports an authentication failure, inspect the
failure category before reconnecting the credential. `AuthMismatchError` can
mean an API-key text transport was selected for a subscription. The CLI text
transport correction is tracked in viamin/agent-harness#590. Preserve the pushed
commit and use supported post-processing recovery; do not rerun coding or edit
run status to hide the failure. The source-closure recovery action currently
accepts only runs in `waiting_recovery`.

Hardware user and project limits are intended to apply independently per
execution host; tenant quotas and other policy gates retain their cross-host
scopes. RDR-083 and #5913 track that change. Do not raise a shared limit to bypass
local pressure. Verify scheduler adoption and a normal host-specific admission
result before relying on the new scope.

Track Claude flow acceptance and the remaining Codex remote gates in the
[subscription acceptance record](../experiments/subscription-runner-acceptance-2026-11-29.md)
and the [Codex remote pilot acceptance](../experiments/codex-remote-pilot-acceptance-2026-12-17.md).

## 7. Measure for 30 days

Alternate comparable eligible tasks between hosts. Keep concurrency, image,
runner/model, service versions, and task mix comparable. Record retries and
failures, including their cost; never count only successful runs.

For each run record provider, run/task ID, runner/model, timestamps, queue time,
execution time, result, failure category, retries, PR URL, merge outcome, image ID,
and any intervention. Keep private infrastructure identifiers out of public logs.
Record CPU, peak memory, disk use, image-cache growth, transfer, and laptop/network
interruptions. Separate provider faults from model failures and application defects.

Use actual invoices at month end:

- Cost per attempted run = allocated infrastructure cost / attempted runs.
- Cost per successful run = allocated infrastructure cost / successful runs.
- Cost per merged PR = allocated infrastructure cost / merged PRs; report undefined
  if no PRs merged and allow time for reviews after the trial ends.
- Also report model charges, flat subscription allocation, success rate, median and
  tail latency, and operator time. Keep shared laptop and Tailscale costs explicit.

Do not project hourly prices over a month while ignoring minimums, caps, storage,
IPv4, transfer, taxes, or unused capacity. Choose based on reliability and effort
as well as cost. A single month of personal projects is not evidence of safe
multi-customer isolation.

## Recovery, renewal, and shutdown

- Keep encrypted backups of Paid's persistent database, application encryption
  keys, and configuration. Test restore. Runner test databases are disposable;
  distinguish them from the control-plane database before deleting anything.
- A laptop configured not to sleep can still reboot, lose network, or lose power.
  Expect callback interruption. Verify recovery without duplicating work.
- On suspected runner compromise: disable its placement, revoke its tailnet access
  and Docker client trust, cancel affected runs normally, rotate exposed provider
  credentials, and rebuild it. The reverse HTTPS grant is deliberately narrow,
  but the callback remains an attack surface.
- Before certificate expiration, replace certificates deliberately, restart Docker,
  update stored client material and runtime files, and repeat positive/negative
  authentication checks. Exercise provider-console recovery independently of SSH.
- At trial end drain runs, verify cleanup, remove unused tailnet grants/devices,
  revoke keys, and delete unwanted servers, disks, snapshots, and billable IPs.
  Confirm billing has stopped. Retain sanitized measurements and encrypted backups.

Setup private keys appear once and are excluded from Turbo history snapshots.
After leaving the key page, generate replacement material rather than relying on
browser Back. Managed-auth cleanup preserves execution failures and cancellation;
when execution succeeds, a credential-harvest failure must still fail visibly.
