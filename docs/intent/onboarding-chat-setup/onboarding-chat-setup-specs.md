# EARS Specs: Onboarding Chat-Led Setup

Status: implementation is shown per claim. This segment is tracked by umbrella
issue #4280; phase issues #4281 (chat bootstrap) and #4282 (onboarding chat
tools) implement the claims below, with tests and code references added as
each ships.

- [x] **ONBOARD-CHAT-001** — When a new account reaches the chat-capable-key
  onboarding step, Paid SHALL present the provider options enumerated from
  `RunnerSupport::API_SERVICE_TYPES` (including OpenRouter's free-model
  option) rather than a separately maintained, divergent list, with one-line
  guidance per option so the user can choose without asking.
- [x] **ONBOARD-CHAT-002** — When a user submits a provider API key during
  onboarding, Paid SHALL create a `ProviderApiKey`, a chat-enabled API-key
  `Runner` matching the chosen service type (including the OpenRouter
  direct-outbound free-model policy), and a `ChatSession` bound to that
  runner in one transactional step, and SHALL redirect the user into that
  chat session rather than back to a form.
- [x] **ONBOARD-CHAT-003** — When key creation fails validation (e.g. a
  401/403 from the provider), Paid SHALL surface a friendly retry without
  losing the user's place in the onboarding step. Paid SHALL use the
  `agent_harness` proxy-health check with the submitted key before persisting
  service types with a checkable fixed runner, and SHALL queue the
  harness-backed runner-runtime validation for the remaining service types.
- [x] **ONBOARD-CHAT-004** — When an onboarding chat session is active and
  setup is incomplete, `ChatSessions::BuildSystemPrompt` SHALL inject a
  setup-interview persona that asks what tools the user uses (agent-run
  runners, Linear), never re-asks a step `OnboardingStep` already recorded as
  complete, and offers to explain any setting via the product-docs tool.
- [x] **ONBOARD-CHAT-005** — When the onboarding assistant needs to reason
  about what remains to configure, it SHALL call `get_onboarding_status`,
  `list_runners`, and `get_account_capabilities` to read current state rather
  than inferring or guessing it from conversation history alone.
- [x] **ONBOARD-CHAT-006** — When the onboarding assistant creates a runner,
  tracker configuration, or project on the user's behalf, it SHALL do so only
  through the confirmed write tools `create_runner`,
  `create_tracker_configuration`, and `create_project`, each requiring
  explicit human confirmation before the write executes; the model SHALL NOT
  be able to set the `confirmed` field itself.
- [x] **ONBOARD-CHAT-007** — When a tracker configuration requires an OAuth
  handshake, the corresponding write tool SHALL return a connect URL for the
  user to follow rather than attempting the handshake inside the chat.
- [x] **ONBOARD-CHAT-008** — When a chat-guided onboarding step is completed,
  the assistant SHALL record it through `complete_onboarding_step`
  (delegating to `Onboarding::CompleteStep`); no tool SHALL exist that skips
  or fast-forwards a step without it being actually configured.
- [x] **ONBOARD-CHAT-009** — When a user asks what a setting or Paid feature
  is for, the assistant SHALL answer using `get_product_docs` against a
  curated, version-controlled docs corpus, and SHALL NOT answer from model
  memory alone.
- [x] **ONBOARD-CHAT-010** — When onboarding completes, Paid SHALL consider
  the account minimally set up only once it has a chat-capable runner, at
  least one project, a GitHub credential, an agent-run runner, and a chosen
  operating profile recorded in `OnboardingStep` state, with Linear optional.
- [x] **ONBOARD-CHAT-011** — While the chat-led flow is available, the
  existing form-based onboarding steps SHALL remain independently usable
  end-to-end, and progress made through either path SHALL be reflected in the
  same shared `OnboardingStep` records.
- [x] **ONBOARD-CHAT-012** — When a tool result would otherwise include a
  provider secret, every onboarding tool response SHALL mask it (e.g.
  `masked_api_key`) and SHALL NOT include the raw secret value.
- [x] **ONBOARD-CHAT-013** — When `create_runner` receives a
  `provider_api_key_id`, it SHALL reject any key that does not belong to the
  current user/account rather than attaching another tenant's credential.

- [x] **ONBOARD-CHAT-016** — When onboarding connects a first GitHub
  repository, the assistant SHALL ask for the intended repository, inspect
  current capabilities, reuse an installation that covers it, and honor an
  explicit PAT preference. When no installation covers it, the assistant
  SHALL recommend the configured paid-agents App install flow first, explain
  repository selection or access editing, refresh capabilities after the
  asynchronous callback, and explicitly report pending or missing access
  before a confirmed `create_project` uses the matching installation ID.
  The assistant SHALL offer the secure PAT settings route as an alternative,
  SHALL never request a secret in chat, and SHALL report the administrator
  configuration prerequisite without an install link when the App is
  unconfigured.
  *Code:* `ChatSessions::BuildSystemPrompt`,
  `Tools::GetAccountCapabilities`.
  *Test:* `spec/services/chat_sessions/build_system_prompt_spec.rb`,
  `spec/mcp/tools/complete_onboarding_step_tools_spec.rb`.

- [x] **ONBOARD-CHAT-014** — When onboarding resolves its initial preferred
  Low-tier chat model while the catalog is refreshing, it SHALL resolve against
  a completed catalog-and-availability snapshot and select an eligible Medium
  or High candidate when Low is absent. When that snapshot has no eligible
  compatible model, it SHALL roll back bootstrap records and report a
  structured actionable rejection reason that distinguishes runner
  incompatibility from missing chat-tool support rather than treating the
  transient or genuine condition as a successful setup. This includes the
  pre-runner direct-provider lookup; a genuinely empty provider SHALL return
  `catalog_empty` with recovery guidance without leaving bootstrap records,
  including when its caller handles rejection inside another transaction.
  OpenRouter free-policy bootstrap SHALL require an eligible free chat
  candidate or report `free_model_unavailable` and roll back; a usable
  candidate SHALL leave the welcome session model unset for first-use free
  selection without substituting a paid model.
  *Code:* `Onboarding::ConfigureChatRunner`, `Models::CatalogSnapshot`,
  `ChatSessions::CuratedModelOptions`, `ChatSessions::ModelUnavailableError`.

- [x] **ONBOARD-CHAT-015** — When a new API-key onboarding runner resolves
  its initial Low-tier chat model, Paid SHALL apply only fresh unavailable
  availability evidence scoped to that runner's account. Global evidence and
  evidence for another authentication mode SHALL remain diagnostic; the
  runner/auth compatibility contract continues to reject globally incompatible
  models before availability filtering.

- [x] **ONBOARD-CHAT-017** — When an onboarding welcome `ChatSession` is
  incomplete, unarchived, and has no user message, Paid SHALL show the
  keyboard-accessible starter questions “Help me set up my first project”,
  “What can Paid do?”, and “What’s left to set up?” above the normal composer,
  with the project question styled as the primary action. Paid SHALL identify
  that session from `metadata["onboarding"]`, not its title, and SHALL hide the
  questions for completed accounts, archived sessions, ordinary chats, and
  sessions with a user message. Activating a question SHALL submit its exact
  text once through the normal chat message path without sending on page load;
  duplicate activation while a submission is pending SHALL not create another
  turn, and a failed submission SHALL restore a retry affordance only while the
  session still has no rendered user message, so a rejection after a user turn
  exists keeps the questions hidden. The
  onboarding interview SHALL use the existing checklist tools for project and
  remaining-setup questions and `get_product_docs` for the product question;
  existing explicit-confirmation requirements for writes remain unchanged.

ONBOARD-CHAT-014 transition/empty-provider regressions:
`spec/services/onboarding/configure_chat_runner_catalog_transition_spec.rb`,
`spec/services/onboarding/configure_chat_runner_empty_catalog_spec.rb`.

OpenRouter free-policy bootstrap regressions:
`spec/services/onboarding/configure_chat_runner_free_catalog_spec.rb`.

- [x] **ONBOARD-CHAT-018** — When a workspace has an active GitHub App
  installation, the onboarding forms SHALL allow the user to complete GitHub
  setup and connect a covered repository without a personal access token.
  The first-project form SHALL accept exactly one active account credential.
  An inaccessible repository or unavailable installation SHALL leave the
  step retryable without creating a project. When no credential is available
  and the App is configured, Add Project SHALL offer the installation flow,
  and the App installation SHALL return the user to the page that started it.
  Add Project SHALL reject inactive credentials and verify App access even
  when the browser submits cached metadata. The first-project form SHALL
  retain the entered repository and credential choice after a failed attempt.
  *Code:* `app/controllers/onboarding_controller.rb`,
  `app/controllers/github_app/installations_controller.rb`,
  `app/views/onboarding/show.html.erb`,
  `app/views/onboarding/steps/_github_token.html.erb`,
  `app/views/onboarding/steps/_first_project.html.erb`,
  `app/views/projects/new.html.erb`.
  *Tests:* `spec/requests/onboarding_spec.rb`, `spec/requests/projects_spec.rb`,
  `spec/requests/github_app/installations_spec.rb`.
