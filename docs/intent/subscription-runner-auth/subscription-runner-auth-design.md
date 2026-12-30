---
parent: PAID
prefix: SUBSCRIPTION-RUNNER-AUTH
---

# Low-Level Design: Subscription Runner Auth

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment backfills the implemented managed subscription-runner auth lifecycle
> described in `docs/rdrs/RDR-041-subscription-runner-auth-lifecycle.md`.

## Managed-only subscription authentication (#6443)

Subscription execution for registered managed providers uses account-scoped
`RunnerCredential` records captured
through Runner Logins. Host directories, environment tokens, and control-plane
CLI sessions are not credential sources. Provisioning never copies, mounts,
refreshes, or writes back host authentication. Missing or unusable managed
credentials require reconnection; subscription selection must not substitute API
billing. Explicit API-key runners retain proxy authentication.

Managed credential leases, refresh, provenance, and generation-checked harvest
remain unchanged. Scheduled maintenance and health checks inspect only managed
credentials. Historical `host_forwarded` telemetry remains readable but never
authorizes new execution. Gemini and Copilot use managed native configuration;
the picker exposes only registered flows, so adding either provider's interactive
login later requires its own supported runner-login implementation.

Host selection and provisioning resolve managed auth through the same eligibility
service, using the shared lifecycle's fresh-before-refreshable selection. Runners
outside the managed provider registry retain their independent supported auth
contracts. Auth notifications use the same selection order and disregard failed
refresh attempts from before the selected credential's current generation.
Claude execution checks its recorded generation before refresh or materialization;
a replaced login requires reprovisioning. Shared-lease cleanup and diagnostic
failures preserve an earlier execution failure.

## Purpose

Paid supports subscription-auth CLI runners whose credentials are native OAuth
or session artifacts rather than normal provider API keys. The system must keep
the canonical credential state in Paid, materialize only the runtime form each
CLI expects, and enforce managed authentication on every backend.

## Shipped Behavior

The provider-neutral contract lives in `Runners::SubscriptionAuthProviders` and
`Runners::SubscriptionAuthMaterializers`. Together they classify managed
credentials, describe how each provider materializes runtime auth, and expose
whether that managed materialization is remote-safe. Local backends may use
registered managed materializers that are not remote-safe. Codex materialization
requires a nonempty string account identity and subscription billing before and
after renewal. Deferred Claude renewal supplies the execution auth marker only
after verified materialization. Claude and OMP refresh persistence checks the
pre-exchange generation under a short row lock, preserving concurrent reconnects
and revocations.

Claude native expiry values use Unix milliseconds. A shared credential parser
normalizes those values, Unix seconds, and ISO dates for managed classification,
managed refresh scheduling, and auth health. Malformed expiry remains unknown.

Claude remains remote-safe through managed env/native-file materialization with
server-side refresh semantics. Codex materializes a managed `auth.json`, uses a
login-scoped refresh/materialization lease with concurrent command execution,
and supports remote placement through its managed native-file materializer.
Remote acceptance requires an actual selected-credential run and successful cleanup;
registry eligibility alone does not establish operating acceptance. Gemini and
Copilot regenerate minimal native config files from managed credentials and are
remote-safe for the shipped acceptance scope. Gemini's refresh/harvest is
blocked on the `agent-harness` release that adds the Google OAuth2
refresh-token exchange, and Copilot's provider-owned login flows and harvest
behavior remain deferred follow-on work.

Codex acquires its credential lease only for login preparation: canonical refresh
and native credential materialization. The lease is released before CLI preflight
or command execution, allowing concurrent sessions sharing one credential.
Canonical writeback uses a short row lock and rejects stale or revoked provenance.
Standalone Codex request identities bind the selected credential and its captured
generation. The endpoint signs a separate materialization receipt with that
record's post-refresh generation and the execution nonce. The transport commits
the receipt after writing the credential files. Harvest verifies that receipt
for the captured record and execution, then retains the generation guard against
later canonical updates. The receipt cannot authenticate a credential request.
Post-command harvest runs even when execution raises and preserves that failure.
A source digest bound to the container lifecycle survives activity
reconnection and prevents an older host-backed session overwriting a newer login.
Other rotating runners retain their execution lease.

Provisioning initializes the private Claude config tmpfs for the non-root agent.
Native credential writes use private file permissions and must succeed before
materialization success is recorded; a failed or indeterminate write stops
provisioning without exposing credential content.

Provisioning records managed auth telemetry and rejects missing or unusable
managed credentials independently of the retired rollout flag.

Claude browser login runs in a fresh isolated container, using an upgraded
Docker exec connection with a pseudo-terminal for browser-code input. A finite
session deadline bounds the stream; process exit releases the input-copy thread
before final status and credential capture. Host login state is not required.
OAuth URL capture waits for a delimiter across stream chunks and removes terminal
formatting before persisting query values. A terminal control sequence is also
a URL boundary; a newline is not required. The login page offers a sign-in link
with opener/referrer protection and a copy control with accessible feedback.
Login I/O and timers run outside Rails execution and database leases. Short
callbacks re-enter the executor and tenant context and reload the session record.
Blocking code-queue reads use their own Redis connection so they cannot delay
heartbeats or submissions. Worker failure marks the session failed and cleans up
the native process instead of leaving the session running, even when finalization
cleanup has already stopped the worker. Capture requires a
nonempty native access token with a known future expiry. The session row lock
protects the final deadline/state check; canonical credential persistence and
session completion share one database transaction. Docker security
options are applied through HostConfig. Root setup retains CHOWN to initialize
the private tmpfs; the non-root CLI has no effective capabilities.

The start form uses Turbo’s submission state for an immediate busy label and
status indicator, with controls restored after the request ends. After code
submission, an automatically refreshed confirmation screen replaces the form.
Only starting and authorizing states refresh. Completed sessions redirect to a
safe return path or credential management; failed sessions retain their error.
Provider credential-management views distinguish integration API-key/OAuth
credentials from the canonical account-scoped runner OAuth connections used by
subscription CLIs. They show each authorized runner connection's provider,
secret-free status, and expiry, with reconnect and available management
navigation, including revoked and expired records. They never copy native OAuth
payloads into `IntegrationCredential` or expose their contents. This keeps a
safe return to the provider settings page from implying that a completed runner
login did not persist. Runner Settings shows the most recent managed OAuth
connection separately from setup tokens. It uses the shared runtime selector,
which prefers a fresh credential over a newer refreshable credential, and shows
the selected Runner Login when available rather than misclassifying an older
login as a setup token. A selected expired connection explains its required
refresh without performing an exchange during rendering. The page links reconnect recovery to Runner
Logins. It explains that subscription credentials come from Runner Logins; host sessions
are not used by Paid.

Legacy refreshed or rotation-harvested OAuth records may lack the stable login
origin. A completed login session belonging to the credential's account supplies
that provenance; incomplete sessions and non-OAuth credentials do not. Credential
writes preserve the origin so later session retention does not change its meaning.

The runner login UI is now registry-driven. A single Connect Runner surface
enumerates only the registered flows, then delegates to the existing Claude
browser-capture or OpenAI device-code engines with a target `runner_key`.
This lets Claude-browser login capture credentials for both `claude` and `omp`,
and lets the OpenAI device-code flow capture credentials for both `codex` and
`opencode`, while preserving the legacy routes.

That picker is now the single nav-level entry point. The Operations menu
(desktop and mobile) links to it as "Runner Logins," replacing the
Codex-only "Codex Login" item; visibility is gated the same way the picker
itself authorizes (`RunnerCredential` — owner/admin), so the nav item never
promises a flow the viewer can't start. The Runners page no longer has a
standalone "Connect Runner" header button — that verb collided with "Add
Runner," which creates a `Runner` record rather than a credential.
Discoverability for subscription auth is preserved at the two points users
actually need it: the Runners page empty state (when no more runner types
can be added) and the Add Runner form's runner-key field, both of which
link to the same picker. The legacy `new_codex_login_session_path` route
stays mounted for deep links; it just lost its dedicated nav entry.

The Connect Codex and Claude Browser Login pages surface the account's active
managed credential (name, status, expiry — never token material) before a new
login is started, mirroring the one-active-credential guard the runner
credentials UI applies. The login flows themselves stay permissive: completing a
login under a different `credential_name` still creates a concurrent active
credential; the banner warns about it rather than hard-rejecting, so
rotation-by-relogin under the same name keeps working without a revoke step.

Managed materialization now includes `opencode` and `omp`. OpenCode reuses the
managed OpenAI `auth.json` payload at its native credentials path and, like
Codex, keeps that rotating credential on a per-credential lease with post-run
harvest/writeback into the canonical `RunnerCredential`. The pinned
`agent-harness` release registers `opencode` as its own `auth_type: :api_key`
provider, not a `codex` alias, so `exchange_refresh_token_supported?(:opencode)`
is `false` on its own. OpenCode's canonical native auth state is parsed,
persisted, and harvested in the identical `CodexCredentials::Secret`
`auth.json` shape as Codex's, so `Runners::ManagedCredentialLifecycle` remaps
its pre-run refresh exchange to the supported `:codex` `managed_oauth_recovery`
contract (`Runners::RefreshCodexCredential`) the same way it remaps OMP's
exchange to `:claude`. A runner key whose remapped exchange is unsupported is
classified explicitly as `:unsupported_refresh` by both `.readiness` and
`.refresh_if_near_expiry!` — the latter no longer attempts (and logs) a doomed
exchange every tick once that gate fails (audited in
[`oauth-renewal-coverage-audit-2026-12-01.md`](oauth-renewal-coverage-audit-2026-12-01.md),
fixed by #5945). OMP materializes a
broker-import JSON derived from the canonical Claude
credential, refreshes that canonical Claude credential before materialization
when it is near expiry, installs it through `omp auth-broker import`, and
harvests the broker's rotated OAuth state back into the canonical
`RunnerCredential` before releasing the per-credential lease. Both remain
`remote_safe: false` until broader remote-hardening is proven.

Credential readiness is shared by agent provisioning and isolated text
execution. It classifies fresh access, refreshable expiry, revoked state,
missing refresh material, and unsupported refresh without inspecting or
logging token contents. An expired Codex or OpenCode credential is selected
only while its canonical unrevoked auth state can reach the configured
provider-owned OpenAI OAuth client; OMP uses the agent-harness Claude exchange.
The same row and lease serialize refresh and later rotation harvest. If that
exchange cannot make the record fresh, no expired native file is materialized.
When concurrent records exist, a usable fresh credential takes precedence over
a newer expired credential that cannot reach refresh; the latter cannot shadow
the former at routing, readiness, materialization, or harvest boundaries.
All isolated-text routing and dashboard readiness surfaces use this shared
classification, so a recoverable expiry is not reported as missing.
Host-forwarded rotation is retired. No host auth is imported into managed records.

Each rotating managed materialization persists non-secret, trusted provenance
for the specific agent run and container lifecycle: runner key, source,
canonical credential identity, and its generation timestamp. Harvest resolves
that provenance first rather than re-selecting the account's current credential.
Login preparation and writeback resolve their source from the same provenance,
so a later account selection cannot move an older container onto another
managed credential.
It writes only when the recorded managed credential remains unrevoked and at
the same generation. Missing provenance, host-forwarded provenance, a
replacement container, and changed generation are explicit skipped harvests;
they never turn host health or credential freshness into managed readiness.

Test Runner reports the path it actually exercised. A host health check does
not establish which authentication source the harness used, so it reports that
source as unconfirmed. A container smoke test reads only its in-run,
secret-free materialization telemetry before the ephemeral run is deleted and
reports the recorded managed, host-forwarded, or proxy source when available.
Separately, the Test Runner queries the shared managed-credential lifecycle
without attempting refresh, so its response makes clear whether a canonical
managed credential is fresh, refreshable, or requires reconnection for an
isolated acceptance audit. This status never imports host credentials or turns
a successful host smoke test into standalone-audit authorization.

## Affected Credential Remediation

An owner reviews affected records using typed materialization and harvest
history, identifies any harvest with missing or host-forwarded provenance, and
confirms the intended account and subscription identity through a new managed
login before authorizing any credential action. The review records its evidence
and decision in the incident/work item. This workflow does not automatically
restore, revoke, delete, or import credentials, alter provider billing, or
change rollout/native allowances.

Codex recovery adapts the published harness's explicit native-store contract.
While holding the canonical row lease, Paid writes only the selected managed
record into a private temporary `auth.json` with mode `0600`. The public harness
metadata selects its generation and account; recovery receives that explicit
path, generation, account and a 45-second deadline. Paid validates the returned
credentials/metadata envelope against the resulting private store, subscription
billing, the selected identity and fresh usable native credentials before the
existing canonical persistence action. A changed canonical generation or revoked
record cannot be overwritten. Temporary native state is removed on success and
failure, including cancellation. Provider transport and token interpretation stay
in the harness and existing credential interface; no host auth is imported.
OpenCode's refresh exchange reuses this same adapter unmodified — its
canonical record is stored and validated in the identical Codex `auth.json`
shape, so no OpenCode-specific native-store contract exists (#5945). OMP
retains its separate existing exchange contract. Release adoption and actual
selected-credential operating acceptance remain separate gates from this
adapter (#5280, #5262 and #5208).

## Managed Claude maintenance

Scheduled keep-warm refreshes only account-scoped managed credentials under the
shared lifecycle lease. It does not construct a projectless provisioner or
inspect host files. Logs retain bounded outcomes and exception classes without
credential contents.

## Exceptions Preserved

- **Codex uses managed credentials on all backends.** It never copies the host auth
  directory. Rotation writeback must retain the selected subscription account
  and reject missing or changed identity as well as stale canonical generations.
- **Gemini refresh/harvest is blocked on an upstream `agent-harness` release,
  verified against the pinned release rather than assumed.** Gemini's credential
  shape carries a real Google OAuth2 refresh token, but the pinned harness
  exposes no exchange for it (`exchange_refresh_token_supported?(:gemini)` is
  `false`), so Paid does not implement a Google OAuth2 token exchange itself.
  The capability request is
  [viamin/agent-harness#636](https://github.com/viamin/agent-harness/issues/636);
  until a published release advertises the exchange, an expired Gemini managed
  credential requires reconnection.
- **Copilot refresh/harvest remains unsupported pending authorized-session
  evidence and an `agent-harness` exchange capability.** Copilot's authorized
  plaintext-session shape remains unverified (#5947): [current GitHub CLI
  documentation](https://docs.github.com/en/copilot/how-tos/copilot-cli/set-up-copilot-cli/authenticate-copilot-cli)
  says the CLI stores OAuth credentials in the system keychain by default and
  uses `~/.copilot/config.json` only as a no-keychain fallback. The available
  local config was unauthenticated and contained only initialization state, so
  it cannot establish a refresh-token field or token-expiration setting. Its
  parser's accepted legacy payload shapes do not establish a provider refresh
  contract. The pinned harness exposes no Copilot exchange. The shipped scope
  is managed materialization plus fallback preservation, not full
  provider-owned lifecycle management.
- **The full cross-flow renewal-coverage matrix, including non-subscription
  credential flows, lives in**
  [`oauth-renewal-coverage-audit-2026-12-01.md`](oauth-renewal-coverage-audit-2026-12-01.md).

## Managed Claude renewal

Managed native Claude credentials use the canonical record's refresh grant,
including after access-token expiry. Renewal invokes the public harness exchange
in a private child process and config directory, with a finite deadline. Provider
I/O holds no database row lock and never changes the Rails process environment.
A validated native rotation committed before an exchange deadline is observed
is persisted without replaying the provider call. Caller cancellation, including
the activity drain's `Interrupt`, propagates after that bounded write. The write
defers asynchronous cancellation until persistence finishes. Persistence rechecks
the record generation
and revocation under a short lock;
a reconnect or revoke wins over an older exchange. Failed exchanges retain the
canonical state and never substitute host credentials or API keys.
Successful renewal preserves Runner Login origin through the shared lifecycle
metadata projection before recording the new server-refresh source. This keeps
credential-management visibility independent of login-session retention.

Keep-warm runs every five minutes against a ten-minute managed renewal window.
It does not inspect host credentials. Provider failure logs retain the exception
class without its potentially sensitive message. Unreadable records retain their
stored state and do not prevent renewal of healthy records. Deleted accounts are
skipped. Native credentials are seeded into warm containers only after run claim.
Execution and native-file harvest share a per-credential lease;
only the selected record and generation may receive a runtime rotation. A lease
timeout fails closed. Provisioning unit tests isolate the external lease store;
Redis integration tests verify contention, renewal and token-checked release
against a dedicated Redis service in normal, recovery and profiling jobs.
Long-lived tokens have no OAuth renewal operation.
Refresh extends unattended access only while the provider accepts the grant;
revocation, reconsent and usage limits still require their normal handling.

The private exchange child returns only bounded, allowlisted error category,
code, retryability and retry-after fields from the public harness contract.
Provider response text and native exception messages remain discarded. Unknown
metadata and legacy untyped failures remain unavailable, without a re-login claim.

Non-retryable harness authentication errors with the allowlisted codes
`invalid_refresh_token`, `refresh_token_reused`, `refresh_token_revoked` or
`refresh_token_expired` require reconnection. The lifecycle records only the
bounded code, tied to the unchanged canonical generation; maintenance skips that
generation and provisioning reports reconnect rather than a temporary outage.
This does not alter the stored token, expiry or revocation state, and a newer
canonical generation cannot inherit an older failure. Unclassified, transport
and throttling errors retain the grant and report renewal as unavailable; they
do not establish revocation or require a new login. Paid never classifies vendor
text.

Unselected Claude material is optional for another runner's provisioning. It
must not trigger renewal or wait on a busy Claude execution lease. A later
explicit Claude execution resolves and leases managed native auth at that point.
Historical host-forwarded records never authorize new execution or harvest into
a newly discovered managed row.
