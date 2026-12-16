# Connect a Claude subscription

1. Sign in to Paid as an account owner or admin.
2. Open **Operations → Runner Logins → Claude Code** and name the credential.
3. Click **Start Login**. The button and progress indicator show that sign-in is
   starting; the page continues automatically when ready.
4. Click **Open Claude sign-in**. Use **Copy URL** if you need another browser.
5. Complete Claude's sign-in in that tab, then enter the returned code in Paid.
   Keep authorization codes and tokens out of chat, issues, and logs.
6. Paid shows confirmation progress, then returns to Credentials or the page
   where you started. A success message means the managed credential was saved.

The existing Claude subscription runner automatically selects an active managed
credential from the project's account. No API key or host-login copy is needed.
Use **Test Runner** to verify that execution reports **managed** authentication;
a working host login alone does not prove this path.

If sign-in fails or expires, use **Start a new login**. Old URLs and authorization
codes belong to their original live session. Interrupted sessions need a fresh
login after a web-process restart.

See the [acceptance record](../experiments/subscription-runner-acceptance-2026-11-29.md)
for the completed browser walkthrough and remaining execution checks.

## Validating managed credential renewal on a remote Docker host

When the system renews a managed Claude subscription credential and you select a
remote Docker host (such as `hetzner-trial`) for execution, verify the renewed
credential is active and working correctly. This checklist distinguishes managed
subscription execution from an ineligible or host-only check.

**Before starting:** Confirm the managed credential appears in Runner Settings
and shows a fresh expiry. Ensure the remote host is selected and no runner fallback
is configured for this run.

### Evidence of renewed managed execution

1. **Test Runner validation (materialization only)**: In Runners, select the
   Claude subscription runner and choose **Test Runner**. When the smoke test
   completes:
   - The result reports `execution_source: container_smoke_test` and
     `authentication_source: managed`
   - This proves the renewed managed credential materializes and authenticates
     in a provisioned container. The smoke test provisions an ephemeral run on
     the default backend — it is not pinned to the remote Docker host selected
     for real runs, so it does not validate remote-host renewal on its own.
     Confirm the remote host with the host-pinned run evidence below.

2. **Host-pinned run evidence**: After a successful isolated text run or agent
   coding workflow dispatched to the remote host:
   - Provisioning logs report `container.provision.start` with the remote
     host's identifier in the `backend` field (for example
     `backend: hetzner-trial`) and the run's `agent_run_id`, confirming the
     run provisioned on that host
   - Log entries report `container.claude_credentials_seeded` with
     `auth_source: managed` for the same `agent_run_id`
   - Credential files are written with `umask 077` (mode 0600) by the
     provisioning internals, but no log or telemetry field reports the
     resulting file mode and the container is removed after the run. Treat
     the permission as an implementation guarantee, not an operator-observable
     check.

3. **Reject non-managed evidence**: These indicate the managed credential
   was not used:
   - `auth_source: host_forwarded` or a missing managed source in auth-attempt
     telemetry
   - `execution_source: host_harness` with
     `authentication_source: unconfirmed`
   - Container provisioning errors that mention credential setup failures

### Container cleanup

After each run, verify the remote container is removed. Run this on the remote
Docker host itself; seeing the run's labeled container appear there while the
run executes is direct evidence of remote-host placement:

```bash
docker ps -a --filter "label=paid.agent_run_id"
```

After the run finishes, its labeled container should be absent. Accumulating
containers indicate a `DockerOrphanCleanupJob` problem, not a managed credential
lease problem. Follow [Agent Containers Not Cleaned Up](../runbooks/scaling.md#symptom-agent-containers-not-cleaned-up).

### Legacy host-forwarded credentials

Host-forwarded credentials are a separate path for host-path-capable local
backends. They do **not** use the managed renewal process. A remote Docker host
cannot mount the local host credential path, so a missing managed credential
makes that host ineligible with `managed_auth_missing`; it does not fall back to
host-forwarded credentials. Refresh or rotation of local host-forwarded
credentials is not part of this validation flow.

For renewal and managed diagnostics, always create or renew a managed credential
through **Operations → Runner Logins → Claude Code** before selecting a remote
host for the run.

See the [subscription-runner-auth intent](../intent/subscription-runner-auth/)
for the full managed credential lifecycle, including lease, refresh, and harvest
semantics.
