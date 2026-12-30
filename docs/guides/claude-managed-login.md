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

> Use this checklist on a Paid installation running the renewal implementation
> from [#5984](https://github.com/viamin/paid/pull/5984). Verify renewal and
> subsequent use separately.

After the system renews a managed Claude subscription credential, select a remote
Docker host (such as `hetzner-trial`) and verify that the renewed credential is
active. This checklist distinguishes managed subscription execution from an
ineligible or host-only check.

**Before starting:** Identify the managed credential and record its expiry.
For a renewal during provisioning, check the `RunnerAuthAttempt` for that
credential and run. Look for `runner_key: claude`, `auth_source: managed`,
`attempt_stage: refresh` and `result: refreshed`. Confirm the stored expiry
advanced. For renewal outside provisioning, use the corresponding renewal
record. A fresh expiry alone cannot distinguish renewal from a new login.
Select the remote host and disable runner fallback for the coding run.

### Evidence of renewed managed execution

1. **Test Runner validation**: In Runners, select the
   Claude subscription runner and choose **Test Runner**. When the smoke test
   completes:
   - The result reports `execution_source: container_smoke_test` and
     `authentication_source: managed`
   - A successful smoke test confirms managed authentication in an ephemeral
     container on the default backend. Use the coding run below to verify
     execution on the selected host.

2. **Host-pinned run evidence**: Run an agent coding workflow on the remote
   host and confirm a successful Claude provider turn. Check these signals
   for the same run:
   - Provisioning logs report `container.provision.start` with the remote
     host's identifier in the `backend` field (for example
     `backend: hetzner-trial`) and the run's `agent_run_id`, confirming the
     run provisioned on that host
   - Log entries report `container.claude_credentials_seeded` with
     `auth_source: managed` for the same `agent_run_id`
   - The `materialization` auth attempt identifies the renewed credential by
     `runner_credential_id`. Check that the credential was not replaced between
     renewal and provisioning. In Rails logs the event names have a
     `container_manager.` prefix.

   Isolated text requests use the standalone executor and the default backend.
   The host selection, provisioning events and run labels here apply to coding
   runs only.

3. **Check for fallback or incomplete evidence**: Treat these results as
   insufficient to confirm managed execution:
   - `auth_source: host_forwarded` or a missing managed source in auth-attempt
     telemetry
   - `execution_source: host_harness` with
     `authentication_source: unconfirmed`
   - Container provisioning errors that mention credential setup failures

### Container cleanup

On the remote Docker host, replace `123` with the coding run ID. Check during
execution to confirm placement and again after cleanup:

```bash
docker ps -a --filter "label=paid.agent_run_id=123"
```

After cleanup, the command should return no matching containers. For persistent
containers, follow [Agent Containers Not Cleaned Up](../runbooks/scaling.md#symptom-agent-containers-not-cleaned-up).

### Legacy host-forwarded credentials

Host-forwarded credentials are a separate path for host-path-capable local
backends. They do **not** use the managed renewal process. A remote Docker host
cannot mount the local host credential path, so a missing managed credential
makes that host ineligible. When Claude selects host-forwarded authentication,
the remote backend rejects it with `requires_host_bind_mount`.

If the credential requires reconnection, start a new managed login through
**Operations → Runner Logins → Claude Code** before selecting a remote host.

See the [subscription-runner-auth intent](../intent/subscription-runner-auth/)
for the full managed credential lifecycle, including lease, refresh, and harvest
semantics.
