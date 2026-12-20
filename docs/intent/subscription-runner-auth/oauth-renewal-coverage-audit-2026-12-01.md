# OAuth Renewal Coverage Audit (2026-12-01)

> Companion audit artifact for `subscription-runner-auth-design.md` and
> `subscription-runner-auth-specs.md`. Produced for
> [#5930](https://github.com/viamin/paid/issues/5930): inventory every Paid
> OAuth entry point and stored credential, verify renewal capability against
> the pinned `agent-harness` release and public provider contracts, and file
> narrowly scoped follow-ups for uncovered flows. This audit makes no claim of
> live credential renewal or completed unattended acceptance; the devcontainer
> is currently the only operating environment.

## Method

- Traced capture -> encrypted storage -> eligibility -> refresh ->
  materialization/use -> rotation writeback -> revocation for every credential
  model found via `grep -rl "credential\|token\|oauth" app/models app/services`.
- Verified the pinned `agent-harness` 0.46.3 gem's actual
  `AgentHarness::Authentication.auth_capabilities`/`exchange_refresh_token_supported?`
  return values directly (`ruby -I.../agent-harness-0.46.3/lib`), rather than
  trusting Paid's own assumptions about what the harness supports.
- Cross-referenced open tracking issues (#5208, #5280, #5262, #5308, #5931,
  #5932, #5940, #6125) and the closed #2690/#2958-#2966 RDR-041 chain so this
  audit does not rebuild or re-litigate already-tracked work.

## Flow inventory

### Subscription-runner OAuth (RDR-041 managed lifecycle)

| Runner key | OAuth flow / capture | Canonical storage | Expiry representation | Refresh mechanism (verified) | Rotation writeback | Remote-safe | Tests |
|---|---|---|---|---|---|---|---|
| `claude` (managed setup token) | Managed setup-token paste | `RunnerCredential` (`runner_key: "claude"`), encrypted `token` | None; parsed as a long-lived token | None required or available; materialized as `CLAUDE_CODE_OAUTH_TOKEN`, with no native refresh material | N/A | Yes | `subscription_auth_providers_spec.rb`, `provision_spec.rb` |
| `claude` (browser-captured native credential) | Browser-code capture (`ClaudeLoginSessions::InteractiveLogin`) | `RunnerCredential` (`runner_key: "claude"`), encrypted native `claudeAiOauth` JSON | `expires_at` + native `claudeAiOauth.expiresAt` (ms/s/ISO normalized) | **No managed pre-run exchange.** Provisioning materializes this row as-is; `exchange_claude_refresh_token` only keep-warms **host-forwarded** files (#5931). | None for the managed row; host-forwarded files are refreshed in place | Materialization only; not unattended across expiry | `claude_login_sessions/interactive_login_spec.rb`, `provision_spec.rb` |
| `codex` | Device-code login (`CodexLoginSessions::DeviceFlow`) | `RunnerCredential` (`runner_key: "codex"`) | `expires_at` from native `auth.json` `tokens.access_token` expiry | `RefreshCodexCredential` -> agent-harness `managed_oauth_recovery`; **verified supported** (`exchange: true` via codex special case) | Per-credential lockfile lease + post-run harvest (`persist_codex_rotation!`), which rejects a rotation that changes the selected account or introduces API-key billing | Yes for managed native-file credentials (host-forwarded auth stays host-path-bound; #5280/#5262/#5308 own the remaining release-adoption and provenance work) | `managed_credential_lifecycle_codex_recovery_spec.rb`, `provision_codex_managed_auth_2962_spec.rb` |
| `opencode` | Same device-code flow, targets `opencode` | `RunnerCredential` (`runner_key: "opencode"`) | Same shape as Codex (`CodexCredentials::Secret`) | Code calls `AgentHarness::Authentication.exchange_refresh_token(:opencode)`; **verified unsupported** (`auth_capabilities(:opencode) == {auth_type: :api_key, exchange: false, ...}`) -- see finding below | Harvest path (reads CLI-rotated `auth.json` via container exec) is independent of the exchange call and unaffected | No | `managed_credential_lifecycle_spec.rb` (harvest only; pre-#5930 there was no coverage of the exchange-capability gate itself) |
| `omp` | Claude-browser login targets `omp` | `RunnerCredential` (`runner_key: "omp"`), stores Claude-shaped credential | Native `claudeAiOauth.expiresAt` | Remaps exchange key to `:claude`; **verified supported** (reuses Claude's working exchange) | Per-credential lease + post-run SQLite harvest from the OMP auth broker | No (pending remote hardening) | `managed_credential_lifecycle_spec.rb` |
| `gemini` | No Paid-initiated login flow; `RunnerCredential` seeded from captured native `oauth_creds.json` | `RunnerCredential` (`runner_key: "gemini"`) | Google `expiry_date` epoch-ms | None coded; `Base#refresh` returns `unsupported`. **Verified harness-blocked**: `auth_capabilities(:gemini) == {exchange: false, ...}` even though the credential shape carries a real Google OAuth2 refresh token. The same `authentication.rb` and capability values are present in every published release after 0.46.3 through 0.46.9 | None | Yes (materialization only) | `subscription_auth_providers_spec.rb` |
| `copilot` | No Paid-initiated login flow; `RunnerCredential` seeded from captured native `config.json` | `RunnerCredential` (`runner_key: "copilot"`) | Parsed `expires_at`/`expiresAt` if present | None coded; `Base#refresh` returns `unsupported`. **Verified harness-blocked** (`auth_capabilities(:copilot) == {exchange: false, ...}`), and it is not yet verified whether GitHub's Copilot OAuth session is ever expiring+refreshable at all (org-dependent) | None | Yes (materialization only) | `subscription_auth_providers_spec.rb` |

Lock/generation ownership for every rotating key (`codex`, `opencode`, `omp`)
is the per-credential lockfile lease in `Runners::ManagedCredentialLifecycle`
(`managed_auth_lockfile_path` / `with_managed_auth_lease`), plus the
per-materialization provenance record (`SUBSCRIPTION-RUNNER-AUTH-009`) that
binds harvest to the exact container/credential generation that produced it.
Capability API: `Runners::ManagedCredentialLifecycle.readiness` /
`.refresh_supported?` / `.credential_for`.

### Non-subscription credential flows (not OAuth with Paid-owned refresh)

| Flow | Classification | Storage | Renewal | Notes |
|---|---|---|---|---|
| `ProviderApiKey` | User-scoped static provider API key, selected directly by runner/provider paths | `provider_api_keys.api_key`, encrypted | None; this is not an OAuth credential and has no refresh token | Distinct from `IntegrationCredential`: it belongs to a user and supplies an upstream LLM/provider key to compatible runners and providers, rather than an account integration secret. Correctly non-refreshable; no gap. |
| `IntegrationCredential` (GitLab, Bitbucket, Jira, Azure DevOps, Slack, Teams, CI systems, Copilot/Cursor/Devin/Factory interop, signing, LLM-provider keys) | Manual-paste secret; `auth_kind` may be labeled `oauth_token` but capture is `secret` paste only (`integration_credentials_controller.rb`) | `integration_credentials.secret`, encrypted | **None** -- no refresh token field, no renewal job | The `oauth_token` label does not imply Paid-managed OAuth renewal for this model; it is non-refreshable regardless of label. No code behavior is wrong here (expiry/revocation checks work correctly), but the label can mislead a reader of this audit, so the opaque-OAuth classification gap is tracked by [#5940](https://github.com/viamin/paid/issues/5940). |
| `GithubToken` (PAT: `ghp_` / `github_pat_`) | User-pasted long-lived personal access token, classic or fine-grained | `github_tokens.token`, encrypted | None; PATs have no refresh token under GitHub's contract. `GithubTokenHealthCheckJob` detects death and auto-pauses projects | Correctly non-refreshable; no gap. |
| `GithubToken` (OAuth-shaped paste: `gho_` / `ghu_` / `ghs_` / `ghr_`) | User-pasted OAuth credential: `GITHUB_TOKEN_PATTERN`'s `gh[ours]_` branch admits OAuth App user access tokens, GitHub App user-to-server tokens, installation tokens, and refresh tokens, and the create action persists every format-accepted value (`github_tokens_controller.rb`) | `github_tokens.token`, encrypted -- a single string; no refresh token, no minting-app client identity | **Unsupported.** `GithubToken#client` builds its `GithubClient` without a `token_refresher` (`app/models/github_token.rb`), so when an expiring `gho_`/`ghu_` token lapses, `GithubTokenHealthCheckJob` marks it failed and `GithubTokens::AutoPauseProjects` pauses dependent projects instead of renewing it | Not PAT-only and not gap-free: GitHub's expiring-token OAuth flows do support renewal, but only via a `ghr_` refresh token plus the minting app's client credentials, neither of which paste-only capture holds (a pasted `ghr_` is not an API credential). Tracked by [#6125](https://github.com/viamin/paid/issues/6125); umbrella opaque-OAuth classification is [#5940](https://github.com/viamin/paid/issues/5940). |
| `GithubInstallation` / `Github::AppInstallation` | GitHub App installation token | `Rails.cache`, 50-minute TTL | Self-renewing: JWT-signed with the app private key, re-minted automatically on expiry/401 | No stored refresh token because none is needed; no gap. |
| `LinearToken` | Static API key (`lin_api_...`) | `linear_tokens.token`, encrypted | N/A | Correctly non-refreshable; no gap. |
| `ProviderIdentityMapping` / `TrustedProviderIdentity` | Not a credential | Plain columns | N/A | Identity/trust mapping only; holds no secret material. |
| `Containers::StandaloneTextCredential` | Internal signed capability token | Stateless HMAC, short TTL | N/A | Internal authorization, not an external OAuth credential. |
| `PersonalAccessToken` | Paid-issued bearer token for Paid's own `/api/v1` | `personal_access_tokens.token_digest` (SHA-256) | N/A, self-service reissue | Paid is the issuer, not a client of an upstream provider. |

No OmniAuth, authorization-code, or redirect-URI flow exists anywhere in the
codebase outside the subscription-runner-auth set above
(`grep -rl "OmniAuth\|authorization_code\|redirect_uri" app/` returns only
`claude_login_sessions_controller.rb` and unrelated string matches).

## Verified findings

1. **OpenCode's documented pre-run refresh is currently unreachable.**
   `Runners::ManagedCredentialLifecycle::ROTATING_RUNNER_KEYS` includes
   `opencode` and `.readiness` correctly reports `:unsupported_refresh` once a
   credential actually expires (verified: `agent-harness` 0.46.3 reports
   `auth_capabilities(:opencode) == {auth_type: :api_key, exchange: false}`,
   not aliased to `:codex`). But `.refresh_if_near_expiry!` does not consult
   `refresh_supported?` before attempting the exchange, so every near-expiry
   tick makes a doomed call that is caught and logged as a non-fatal warning.
   Filed as [#5945](https://github.com/viamin/paid/issues/5945).
2. **Gemini's refresh is blocked by a verified upstream gap, not a Paid
   omission.** The captured credential shape is a real Google OAuth2
   access/refresh-token payload (a verified public, refreshable contract), but
   the pinned harness exposes no exchange for it
   (`auth_capabilities(:gemini)[:exchange] == false`). The capability request
   is filed upstream as
   [viamin/agent-harness#636](https://github.com/viamin/agent-harness/issues/636);
   no published `agent-harness` release carries a Google OAuth2 exchange for the
   `gemini` provider yet. Filed as
   [#5946](https://github.com/viamin/paid/issues/5946).
3. **Copilot's refreshability is unverified, not confirmed absent.** GitHub
   OAuth App tokens are non-expiring by default and only carry a refresh token
   when the owning org enables token expiration; Paid's own `CopilotCredentials::Secret`
   comment is speculative about where a refresh token would even live. This
   must be verified against a real captured credential before scoping
   implementation. Filed as [#5947](https://github.com/viamin/paid/issues/5947).
4. **Claude's native-credential keep-warm job only maintains host-forwarded
   files**, not managed `RunnerCredential` rows captured through Runner
   Logins. This was already independently discovered and is owned by
   [#5931](https://github.com/viamin/paid/issues/5931) (filed alongside this
   issue from the same walkthrough); this audit does not duplicate it.
5. **Codex's remaining gaps are already tracked and are not rebuilt here**:
   expired-credential readiness ([#5208](https://github.com/viamin/paid/issues/5208)),
   the adapter's native-store recovery contract ([#5280](https://github.com/viamin/paid/issues/5280)),
   release/pin adoption ([#5262](https://github.com/viamin/paid/issues/5262)),
   and harvest provenance binding ([#5308](https://github.com/viamin/paid/issues/5308)).
6. **`GithubToken`'s paste path is not PAT-only.** `GITHUB_TOKEN_PATTERN`'s
   `gh[ours]_` branch admits `gho_`/`ghu_`/`ghs_`/`ghr_` OAuth material, the
   normal create action persists every format-accepted token, and
   `GithubToken#client` passes no `token_refresher`, so an expiring
   OAuth-shaped paste is marked failed by the health check and its dependent
   projects auto-pause rather than being renewed. GitHub's expiring-token
   OAuth contract does support renewal, but it requires the refresh token plus
   the minting app's client credentials, which paste-only capture never holds;
   the remaining user action is a fresh token paste. Filed as
   [#6125](https://github.com/viamin/paid/issues/6125) (umbrella
   classification: [#5940](https://github.com/viamin/paid/issues/5940)).

## Acceptance checklist: unattended operation across actual access-token expiry

Each row states what is actually supported today, honestly, for a run that
starts after the stored credential's access token has expired with no human
re-login in between.

| Runner key | Local Docker | Remote Docker | Remaining user action if unsupported |
|---|---|---|---|
| `claude` (managed setup token) | Not applicable -- the managed setup-token shape is long-lived and carries no access-token expiry to renew | Same | Reconfigure only if the long-lived token is revoked |
| `claude` (native captured credential) | Not yet unattended -- keep-warm only maintains host-forwarded files, not Runner Logins-captured `RunnerCredential` rows (#5931) | Not yet unattended (same gap) | Re-authenticate via Runner Logins once the native credential's access token expires, until #5931 ships |
| `codex` | Not supported today -- expected to be supported once #5208/#5280/#5262 land (readiness, adapter contract, and pin adoption are open); harvest provenance hardening is #5308 | Remote placement enabled for managed native-file credentials (`remote_safe: true`), with generation-, identity- and billing-checked writeback; unattended renewal across actual access-token expiry is still unproven and #5208/#5280/#5262 remain open | Re-authenticate via Connect Codex if refresh fails before those issues ship |
| `opencode` | Not yet unattended across full expiry -- pre-run refresh is a verified no-op at the pinned harness (#5945); only in-container CLI self-refresh + harvest can keep it alive, and only while runs occur before full expiry | Not supported (`remote_safe: false`) | Re-authenticate via Runner Logins once the access token fully expires between runs |
| `omp` | Supported -- reuses Claude's verified-working exchange | Not supported (`remote_safe: false`) | None locally; remote blocked by design |
| `gemini` | Not supported across expiry -- no refresh path exists; materialization works only while the captured token remains valid (#5946, blocked on the agent-harness release requested in [viamin/agent-harness#636](https://github.com/viamin/agent-harness/issues/636)) | Same | Re-authenticate (re-capture `oauth_creds.json`) once the access token expires |
| `copilot` | Unverified whether this even needs action -- may be a non-expiring token (#5947 spike) | Same | Re-authenticate if the credential turns out to be expiring; unknown until #5947 completes |

## Shared contract

The renewal/rotation/error contract for every rotating subscription
credential is: a per-credential row lease (`RunnerCredential#with_lock`)
around refresh, a provider capability check
(`AgentHarness::Authentication.exchange_refresh_token_supported?`, the single
source of truth for whether a runner key can reach `:refreshable` readiness --
never Paid's own `ROTATING_RUNNER_KEYS` list alone), and harvest writing only
to the still-current, unrevoked, same-generation canonical record. This audit
does not change that contract; it verifies that OMP and host-forwarded Claude
credentials currently satisfy it end-to-end. Managed Codex implements the
contract's refresh and rotation pieces, but does not have current end-to-end
unattended coverage: #5208, #5280, and #5262 must land before an expired
stored Codex credential is supported. The managed browser-captured Claude flow,
OpenCode, Gemini, and Copilot do not yet satisfy it; the long-lived Claude
setup-token shape does not require it.
