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
subscription execution from fallback to an API key.

**Before starting:** Confirm the managed credential appears in Runner Settings
and shows a fresh expiry. Ensure the remote host is selected and no runner fallback
is configured for this run.

### Evidence of renewed managed execution

1. **Test Runner validation**: In Runners, select the Claude subscription runner
   and choose **Test Runner**. When the smoke test completes:
   - The result shows an `auth_source: managed` in the materialization telemetry
   - `api_duration_ms` reflects a real Claude response (typically 1000+ ms), not
     an error
   - Token usage is non-zero

2. **Agent execution logs**: After a successful isolated text run or agent coding
   workflow on the remote host:
   - Structured log entries report `managed_auth_telemetry` with `source: managed`
   - Logs do not show `api_key` as the auth source or fallback switches
   - Container provisioning reports successful credential file writes (mode 0600)

3. **Reject API-key fallback evidence**: These indicate the managed credential
   was not used:
   - `auth_source: api_key` or missing managed source in Test Runner
   - `auth_source: unconfirmed` (host-only health check, not managed validation)
   - Provider request duration near zero or an `is_error: true` response
   - Container provisioning errors that mention credential setup failures

### Container cleanup

After each run, verify the remote container is removed:

```bash
# After a managed run, the container should be absent
docker ps -a | grep <run-id>  # Should return no results
```

If containers accumulate (stuck processes), that indicates the managed lifecycle
lease is not being released. Report this to the operations team with the run ID
and the agent-harness version.

### Legacy host-forwarded credentials

Host-forwarded credentials (copied to the remote host beforehand) are a separate
fallback path. They do **not** use the managed renewal process and do **not**
read Test Runner diagnostics in the same way. If no managed credential exists
(missing, revoked, or never created), the system falls back to host-forwarded
credentials when available. This fallback is intentional and preserved for
backwards compatibility; refresh or rotation of host-forwarded credentials is
managed separately and is not part of this validation flow.

For renewal and managed diagnostics, always create or renew a managed credential
through **Operations → Runner Logins → Claude Code** before selecting a remote
host for the run.

See the [subscription-runner-auth intent](../intent/subscription-runner-auth/)
for the full managed credential lifecycle, including lease, refresh, and harvest
semantics.
