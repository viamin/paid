---
parent: PAID
prefix: ONBOARD-CHAT
---

# Low-Level Design: Onboarding Chat-Led Setup

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment records the chat-led onboarding flow tracked by the umbrella issue
> #4280. See `onboarding-chat-setup-specs.md` for per-claim implementation
> status.

## Purpose

A brand-new Paid account cannot bootstrap itself into a working setup today.
The existing onboarding (`OnboardingController`, steps `account_profile →
github_token → first_project → configure_defaults`) covers identity, GitHub,
and posture, but never asks for a chat-capable API key or runner, never asks
what tools the user actually uses (Linear, agent-run runners), and offers no
way to ask "what is this setting for?" mid-flow. Users complete onboarding
with a chat session that immediately fails with `LlmClientConfigurationError`
("Chat requires a configured API-key runner…") and no guided path from there
to a minimal working setup.

This segment records the intended design so the tracked phase issues can
target EARS IDs instead of relying on issue prose alone.

## Connecting an existing repository through the forms

The `github_token` step records how the workspace connects to GitHub. An
active App installation can complete this step without a personal access
token. The first-project form uses the chosen credential to fetch repository
metadata. For an App, refresh the installation's repository list as needed
and check coverage before requesting a repository-scoped token.

The App registration can have installations on GitHub that have yet to be
linked to a Paid account. The empty project page directs users through the
existing signed-in installation flow. Only active installations belonging to
the current account are eligible for project creation. The browser's cached
repository metadata cannot establish installation access. Check the selected
installation against GitHub before saving. Keep the user's form inputs on
retry, including the selected credential.

The installation flow leaves the browser for GitHub, so the page that started
it passes a local return path with the install request. The callback returns
the user there instead of the integrations page.

## Planned Behavior

1. **API key first.** The first step onboarding asks for is a provider API
   key usable for chat, enumerated from `RunnerSupport::API_SERVICE_TYPES`
   (OpenRouter — free models exist — Anthropic, OpenAI, Google AI, DeepSeek,
   Mistral, …) rather than a hard-coded, divergent list.
2. **Start a chat with that key.** The key becomes a `ProviderApiKey`, a
   chat-enabled API-key `Runner`, and a `ChatSession`; the user lands *in*
   that chat rather than back on a form.
3. **Chat-guided setup.** The chat walks the user through the remaining
   minimal setup, adapting to what they report using: agent-run runners
   (container-executable keys from `RunnerSupport.addable_runner_keys`), a
   GitHub project (existing repo or `Projects::CreateBlank`), a GitHub
   connection (App install or PAT), Linear (tracker configuration) if used,
   and an operating profile (e.g. Human-led Feature Factory) via the existing
   configuration-profile plan/apply path.
4. **Q&A throughout.** At any point the user can ask what a setting is for or
   what Paid features exist; the assistant answers from a curated product
   docs corpus, never from model memory.
5. **Done = minimal setup.** The user has: a working chat, a project, a
   GitHub credential, an agent-run runner, optionally Linear, and a chosen
   profile. `OnboardingStep` state reflects what the chat actually
   configured, independent of whether the user went through chat or forms.
6. **Starter questions.** An incomplete onboarding welcome session presents
   three keyboard-accessible questions above the composer: the primary
   “Help me set up my first project”, “What can Paid do?”, and “What’s left to
   set up?”. The session's `onboarding` metadata, not its title, identifies
   this state. Questions are absent for archived sessions, completed accounts,
   ordinary chats, and any session with a user turn. They submit through the
   normal chat path once per activation; an unsuccessful submission restores
   the choices for retry.

## Existing Foundations

The implementation builds on already-shipped primitives rather than new
infrastructure:

- `Tools::Registry.chat_definitions_for` already exposes provider API keys,
  runner-adjacent settings, GitHub issue tools, configuration profiles
  (`list/plan/apply_configuration_profile`), and read tools — see
  `docs/intent/chat-tool-confirmation/` and
  `docs/intent/configuration-profiles-chat/`.
- `ProjectsController#start_setup_chat` and `Projects::BuildSetupPrompt` are
  the precedent for chat-as-setup-interview and for injecting an adaptive
  persona into `ChatSessions::BuildSystemPrompt`.
- `Onboarding::StartOnboarding`, `Onboarding::CompleteStep`, and
  `Onboarding::DefaultPosture`/`Configuration::Profiles` are the precedent for
  transactional onboarding services and posture application.
- `Tools::CreateProviderApiKey` is the precedent for the write-tool
  confirmation contract (`write_operation?` + `confirmed`, stripped from the
  model-visible schema per RDR-028) that every new write tool in this segment
  follows.

## Phase Breakdown

Tracked under the umbrella (#4280):

- **Phase 0 — chat bootstrap** (#4281): shipped the `chat_api_key` onboarding
  step, `Onboarding::ConfigureChatRunner`, credential validation, and chat
  handoff. The service uses the shared runner/service-type contracts, creates
  the credential, runner, welcome chat, and shared step metadata in one
  transaction. It rejects authentication failures from synchronous
  proxy-health checks before writing records and queues the same harness-backed
  check for providers that require a runner runtime.
- **Phases 1–3 — onboarding chat tools and persona** (#4282): read tools
  (`get_onboarding_status`, `list_runners`, `get_account_capabilities`), write
  tools (`create_runner`, `create_tracker_configuration`, `create_project`,
  `complete_onboarding_step`), the `get_product_docs` corpus, and the
  onboarding persona section in `ChatSessions::BuildSystemPrompt`.
- **Phase 4 — v1 hardening** (folded into #4282): key validation edge cases,
  docs corpus review, and the security checklist (no secrets in tool results,
  scoped `provider_api_key_id` ownership checks, no internal-only content in
  the docs corpus).

## What This Is Not

- **Not a replacement for the step forms.** Users who prefer plain forms keep
  that path; the chat-led flow is additive and both share `OnboardingStep`
  state. No feature removes `OnboardingController`'s form steps.
- **Not a billing/plan setup flow.** Billing remains out of scope for this
  segment.
- **Not an in-chat OAuth handshake.** GitHub App installs and other
  OAuth-style connections link out to the existing controller flows; the chat
  never attempts to perform the handshake itself.
- **Not a free-form settings editor.** Write tools are narrowly scoped
  (create runner, create tracker configuration, create project, mark a step
  complete); there is deliberately no `skip_onboarding_step` tool, so the
  model cannot fast-forward the wizard on the human's behalf.

## Implementation

Phase 1–4 tools and the chat persona are implemented by #4282. The curated
product-docs corpus is version controlled at `config/onboarding_product_docs.yml`.

### GitHub repository connection

For a first project, the chat asks for the intended `owner/repository` before
selecting a credential. It reads fresh onboarding status and account
capabilities, reuses an active App installation whose cached repository
coverage includes that repository, and honors an explicit request to use an
existing PAT. Otherwise, when the deployment's paid-agents App is configured,
it recommends the existing Integrations install flow first and tells the user
to select the intended repository. A partial installation is edited at GitHub
to grant that repository; an install callback is asynchronous, so the chat
refreshes capabilities and reports pending or missing access rather than
creating a project prematurely. The chat offers the secure PAT settings route
as an alternative and never accepts a secret in conversation.

Capability data makes App readiness explicit and includes safe install and PAT
settings routes only when appropriate. An unconfigured deployment reports the
administrator prerequisite and does not expose an App-install link. Once a
matching credential is available, `create_project` still requires its existing
human confirmation and matching installation ID or token ID.

### Catalog-safe chat bootstrap

Onboarding resolves its initial model through the shared tier-preference
resolver and one shared catalog snapshot. Low is preferred, then Medium and
High, so an otherwise eligible Medium or High model bootstraps valid credentials.
`ModelsSyncJob` prepares the RubyLLM registry snapshot before taking its
exclusive transaction-scoped catalog lock, then seeds from that snapshot and
reconciles availability; curated chat resolution holds the corresponding
shared lock while it applies catalog, tool capability,
availability, verified-model, and project/operator-policy filters. A refresh
therefore cannot expose an intermediate provider catalog to a new account.

If the completed snapshot contains no eligible compatible model, bootstrap rolls
back its credential, runner, and session and reports a typed reason: empty
catalog, runner incompatibility, tool-capability mismatch, unavailability,
verified-model restriction, operator/project policy restriction, or lack of a
compatible candidate.

For a runner backed by a newly submitted provider API key, only fresh
account-scoped unavailable evidence may remove a catalog candidate. A global
availability result is periodic runner-contract evidence rather than proof
about the new key; `Runners::ModelCompatibility` remains the gate for global
runner/auth incompatibility.

## Consistent bootstrap catalog errors

After the bounded key health check, `ConfigureChatRunner` holds the shared
catalog snapshot through its entire atomic key/runner/chat/step transaction.
This includes the early direct-provider model lookup, before a runner exists,
so first publication of a provider catalog cannot look genuinely empty while
sync is still reconciling availability. A genuinely empty direct-provider
catalog raises the shared structured `catalog_empty` error with provider
context and recovery guidance, and rolls back all bootstrap records (#4668).
The snapshot supplies a nested transaction/savepoint, so a caller that catches
a model rejection inside its own transaction cannot commit a partial key or
runner. The shared error accepts provider context when no runner exists yet.
The preferred Low/Medium/High fallback policy remains unchanged.

OpenRouter's free-policy bootstrap checks `FreeModels::SelectChatModel` inside
that snapshot before marking the step complete. A missing or ineligible free
catalog returns the structured `free_model_unavailable` recovery reason and
rolls back the key/runner/session. A usable candidate does not pin the welcome
session model: its model remains unset, preserving free selection at first
use without substituting a paid route. Eligibility is a catalog check, not
proof of live provider/key availability; existing asynchronous key validation
remains authoritative for providers without a bounded proxy health check.
