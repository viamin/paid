# EARS Specs: API-Mode Interactive Chat

- [x] **CHAT-API-028** — When an untouched inline chat reaches its idle timeout,
  Paid SHALL retain it as a closed, resumable conversation in the sidebar.
  Explicitly closing an untouched chat SHALL still remove it. When a full-page
  HTML chat link names a missing or inaccessible session, Paid SHALL redirect
  to the chat index with the same generic notice in either case; JSON and
  embedded requests SHALL retain a not-found response.
  *Tests:* `spec/services/chat_sessions/expire_idle_inline_spec.rb`,
  `spec/jobs/chat_sessions/idle_reaper_job_spec.rb`,
  `spec/requests/chat_sessions_spec.rb`, `spec/services/chat_sessions/close_spec.rb`.
  *Code:* `ChatSessions::ExpireIdleInline`, `ChatSessions::IdleReaperJob`,
  `ChatSessionsController#set_chat_session`.

- [x] **CHAT-API-029** — When a chat session is updated without moving between
  the active and archived sidebar lists, Paid SHALL refresh its card with one
  prepend stream event and SHALL NOT broadcast a separate removal. Selecting
  another chat SHALL leave the previously selected session in its sidebar list.
  When a live update prepends a card also present in a lazy pagination frame,
  Paid SHALL keep the refreshed card and remove the older duplicate.
  Moving a session between the two lists SHALL remove its card from the old
  list and prepend it to the new one.
  *Tests:* `spec/models/chat_session_spec.rb`,
  `spec/lib/chat_session_list_controller_node_harness_spec.rb`.
  *Code:* `ChatSession#broadcast_sidebar_refresh`,
  `app/javascript/controllers/chat_session_list_controller.js`.

- [x] **CHAT-API-026** — When non-free-policy API-key chat creates a session,
  executes a legacy Automatic session, or switches to a fallback runner, Paid
  SHALL use the same curated Low/Medium/High resolver. Automatic Low selection
  SHALL order Low, Medium, High; Medium SHALL order Medium, Low, High; High
  SHALL order High, Medium, Low. An eligible alternate tier SHALL be selected
  when the preferred tier is absent, while catalog, availability, auth/transport,
  tool, privacy, budget, operator, project, permission, and free-policy gates
  remain enforced. Explicit concrete selections SHALL be attempted without
  same-runner substitution. Requested selection and effective runner/model/tier
  SHALL be persisted separately with a substitution reason; ambiguous legacy
  stored models are explicit. Provider fallback SHALL retain an explicit
  preference and resolve an eligible automatic model only on its alternate
  runner. Empty compatible candidate sets remain actionable failures.
  Free-policy runners remain unpinned at creation so CHAT-API-018
  remains authoritative. OpenAI
  Low, Medium, and High SHALL resolve to GPT-5.6 Luna, Terra, and Sol
  respectively.
  *Tests:* `spec/services/chat_sessions/create_spec.rb`,
  `spec/services/chat_sessions/build_llm_client_spec.rb`,
  `spec/services/chat_sessions/fallback_runners_spec.rb`.
  *Code:* `ChatSessions::CuratedModelOptions`, `ChatSessions::Create`,
  `ChatSessions::BuildLlmClient`, `ChatSessions::FallbackRunners`.

- [x] **CHAT-API-018** — When building a chat client for a free-policy
  OpenRouter runner, Paid SHALL select from the current synced free catalog,
  requiring active, unexpired, text-output models with tools and at least
  128,000 context tokens. Paid SHALL exclude routing aliases, operator-disabled
  and below-quality-bar models, project exclusions and disallowed providers,
  and models under a runner-specific rate limit. An eligible session model
  SHALL be retained; otherwise Paid SHALL select by catalog capability score
  descending and model ID ascending. No eligible model SHALL produce an
  explicit configuration error. Subsequent client builds SHALL reflect catalog
  refreshes without rewriting runner tier preferences. Chat fallback into a
  free-policy runner SHALL use the same pool.

- [x] **CHAT-API-019** — Before each managed free-model API request, Paid
  SHALL apply model exclusions and provider restrictions from every primary
  and reference project currently attached to the chat. While the API
  transport cannot enforce OpenRouter data-collection and ZDR routing, Paid
  SHALL reject confidential or restricted project context before sending it.
  The shared free-model selector SHALL apply the same rejection for free `pi`
  and `omp` runners regardless of transport, because those runners likewise
  cannot enforce the required privacy routing.
  An unavailable free-model fallback SHALL be skipped so later configured
  usable fallbacks can be tried without changing the session to the unusable
  runner. Broader container lifecycle and mutation behavior remain owned by
  the RDR-037 chat segments.
  *Test:* `spec/services/free_models/select_chat_model_spec.rb`.
  *Code:* `FreeModels::SelectChatModel.for_session`.

- [x] **CHAT-API-020** — When API-mode chat sends Paid tool definitions to an
  OpenAI-compatible provider, every advertised tool parameter schema SHALL
  have an object root and SHALL NOT use a root-level `oneOf`, `anyOf`,
  `allOf`, `enum`, `const`, or `not` keyword. `trigger_agent_run` SHALL retain
  its alternatives (an issue, a custom prompt, or `lid_planning` plan docs)
  through Paid argument validation before an agent run is created.
  For `goal: review`, the tool SHALL require an existing pull-request record,
  retain its PR number on the queued run, reject invalid targets before
  activation, and reject a PR already held by a blocking run of any goal,
  whether attached by issue or PR number, without creating or activating work.
  *Tests:* `spec/mcp/tools/trigger_agent_run_spec.rb`,
  `spec/mcp/tools/registry_spec.rb`,
  `spec/services/chat_sessions/build_llm_client_spec.rb`.
  *Code:* `Tools::TriggerAgentRun.input_schema`,
  `Tools::TriggerAgentRun#perform`, `Tools::Registry.chat_definitions_for`,
  `ChatSessions::BuildLlmClient::HttpClient#format_tools`.

> Testable claims for the shipped API-mode portion of interactive chat. Status
> markers: `[x]` implemented · `[ ]` active gap · `[D]` deferred.

- [x] **CHAT-ISOLATION-001** — When an interactive API-key chat turn performs
  inference, Paid SHALL execute the normalized `AgentHarness::Api::ChatTransport`
  request inside a disposable isolated text container. Rails SHALL retain the
  conversation, request sequence, streaming relay, usage accounting, runner
  fallback, and tool-confirmation loop, and SHALL treat every returned tool call
  as untrusted. The inference container SHALL receive only the selected runner's
  short-lived credential material through the credential broker; it SHALL NOT
  mount a Rails workspace or receive broad provider secrets. A failed isolated
  execution SHALL surface its classified chat error and SHALL NOT fall back to
  host inference. The isolated execution and its container-side harness SHALL
  retain the parent request's wall-clock deadline rather than allocating a new
  full request budget after container provisioning.
  *Tests:* `spec/services/chat_sessions/isolated_transport_spec.rb`,
  `spec/services/chat_sessions/build_llm_client_spec.rb`,
  `spec/services/chat_sessions/harness_transport_spec.rb`.
  *Code:* `ChatSessions::IsolatedTransport`,
  `Containers::StandaloneTextExecutor`,
  `ChatSessions::BuildLlmClient::HttpClient`.

- [x] **CHAT-API-001** — When a user creates or opens an API-mode chat session,
  the system SHALL persist and expose an active inline chat session with a
  system prompt and session/message routes, defaulting to
  `container_capability: none`; the legacy `mode=api` input SHALL resolve to
  the same inline behavior, while legacy `mode=workspace` remains only a
  compatibility shim into the RDR-037 capability model.
  *Tests:* `spec/requests/chat_sessions_spec.rb`,
  `spec/services/chat_sessions/create_spec.rb`.
  *Code:* `ChatSessionsController#create_params`,
  `ChatSessionsController#container_capability_for_legacy_mode`,
  `ChatSessions::Create#call`,
  `ChatSessions::Create#persist_system_message`.

- [x] **CHAT-API-030** — When a user opens the full-page chat without an
  unstarted, untitled personal chat, Paid SHALL create one reusable draft. A
  later load, including concurrent loads, SHALL reuse that draft rather than
  creating another. A configuration-free load SHALL leave the reusable draft
  unchanged, while a create request with explicit session configuration SHALL
  apply that configuration to the reusable draft. The first persisted user
  message SHALL mark the draft started, after which a later load MAY create a
new draft. Before deleting duplicate drafts while establishing this invariant,
Paid SHALL release each draft's provisioned workspace resources. Archived
drafts SHALL NOT participate in the one-draft invariant;
  a load after the user's blank draft is archived SHALL create a fresh draft,
  and restoring an archived blank draft SHALL discard the newer blank draft
  rather than collide with the invariant.
  Started chats and scoped Inbox or exploration chats SHALL remain
  unaffected. If a duplicate draft gains dependent records during a rolling
  deploy, the migration SHALL mark it started rather than delete it or fail on
  its foreign-key references. If the unique index is invalid, a repair SHALL
  preserve surplus closed blank sessions by archiving them and rebuild the
  index; an active, content-bearing, or resource-backed duplicate SHALL stop
  the repair for review.
  *Tests:* `spec/system/chat_unstarted_draft_spec.rb`,
  `spec/services/chat_sessions/create_spec.rb`,
  `spec/services/chat_sessions/create_call_concurrency_spec.rb`,
  `spec/services/chat_sessions/unarchive_spec.rb`,
  `spec/services/chat_sessions/unarchive_call_concurrency_spec.rb`,
  `spec/migrations/add_started_at_to_chat_sessions_spec.rb`,
  `spec/migrations/repair_unstarted_personal_chat_index_spec.rb`.
  *Code:* `ChatSession.unstarted_untitled_personal`, `ChatSession#start!`,
  `ChatSessions::Create#call`, `ChatSessions::WorkspaceCleanup#call`,
  `ChatMessage#mark_chat_session_started`,
  `db/migrate/20261113164248_repair_unstarted_personal_chat_index.rb`.

- [x] **CHAT-API-002** — When an API-mode chat turn is sent through JSON, SSE,
  or ActionCable, the system SHALL persist the user/assistant conversation,
  stream start/chunk/tool/completion events, and return a paused status instead
  of an error when the loop stops for a write-tool confirmation. A result with
  neither usable text nor callable tools SHALL instead persist the shared
  failed-turn system notice and its Retry affordance; it SHALL NOT be exposed
  as an assistant answer on any transport surface.
  *Tests:* `spec/requests/chat_messages_spec.rb`,
  `spec/channels/chat_channel_spec.rb`,
  `spec/jobs/chat_sessions/process_message_job_spec.rb`,
  `spec/services/chat_sessions/send_message_spec.rb`.
  *Code:* `ChatMessagesController#create`,
  `ChatMessagesController#stream_sse_response`,
  `ChatMessagesController#assistant_response_payload`,
  `ChatChannel#send_message`,
  `ChatSessions::ProcessMessageJob#perform`,
  `ChatSessions::SendMessage#call`.

- [x] **CHAT-API-022** — When a streamed ActionCable or SSE chat response
  emits text chunks, each chunk SHALL carry a positive, stream-local sequence
  number. The browser SHALL append only contiguous chunks for its active
  stream, discard a temporary bubble after a duplicate or gap, and never
  retain a temporary bubble after completion or error. The persisted assistant
  render remains the transcript authority, and temporary bubbles SHALL NOT be
  eligible as transcript-navigation response anchors.
  *Tests:* `spec/lib/chat_controller_node_harness_spec.rb`,
  `spec/jobs/chat_sessions/process_message_job_spec.rb`.
  *Code:* `ChatSessions::ProcessMessageJob#perform`,
  `ChatSessions::ResolveToolCallJob#perform`,
  `ChatSessions::ResumeRateLimitedJob#resume`,
  `ChatMessagesController#stream_sse_response`,
  `ChatMessagesController#stream_resolve_response`,
  `chat_controller.js#handleMessageChunk`, `#handleMessageComplete`,
  `#lastAssistantTextResponse`.

- [x] **CHAT-API-003** — When the API-mode chat loop receives tool calls, the
  system SHALL execute authorized read-only tools inline, advertise write tools
  without model-supplied confirmation, persist pending write-tool confirmation
  messages, and record token usage even for turns that pause before a final
  assistant message is emitted.
  *Tests:* `spec/services/chat_sessions/agent_loop_spec.rb`,
  `spec/mcp/tools/registry_spec.rb`,
  `spec/jobs/chat_sessions/process_message_job_spec.rb`.
  *Code:* `Tools::Registry.chat_definitions_for`,
  `ChatSessions::AgentLoop#run`,
  `ChatSessions::AgentLoop#process_tool_call`,
  `ChatSessions::AgentLoop#process_write_tool_calls`,
  `ChatSessions::AgentLoop#pause_for_confirmation`.

- [x] **CHAT-API-004** — When a pending API-mode write-tool confirmation is
  approved or denied, the system SHALL atomically claim the pending row, inject
  `confirmed: true` only on approval, persist the tool result, and resume the
  loop only after the last pending confirmation has been resolved.
  *Tests:* `spec/requests/chat_messages_spec.rb`,
  `spec/services/chat_sessions/resolve_tool_call_spec.rb`.
  *Code:* `ChatMessagesController#resolve`,
  `ChatMessagesController#stream_resolve_response`,
  `ChatSessions::ResolveToolCall#call`,
  `ChatSessions::ResolveToolCall#claim_resolution!`,
  `ChatSessions::ResolveToolCall#confirmed_arguments`,
  `ChatSessions::ResolveToolCall#resume_loop_unless_other_pending`.

- [x] **CHAT-API-005** — When API-mode chat usage is recorded, the system SHALL
  attribute token usage to the chat session and surface aggregated token and
  cost totals through the chat session APIs so operators can observe chat
  consumption without conflating it with agent-run totals.
  *Tests:* `spec/requests/chat_messages_spec.rb`,
  `spec/requests/chat_sessions_spec.rb`,
  `spec/services/chat_sessions/send_message_spec.rb`.
  *Code:* `TokenUsageTracker.track`,
  `TokenUsageTracker.record_per_request_usage`,
  `ChatSessionsController#session_scope_with_token_totals`,
  `ChatSessionsController#session_json`.

- [x] **CHAT-API-006** — When an API-mode chat runner raises a provider error
  such as a rate limit, the system SHALL retry the turn on a usable API-key
  backed replacement runner, preferring a runner newly selected on the chat
  session and then falling back through chat fallback-enabled runners; inline
  chat runner selectors SHALL only offer runners that can build an API chat
  client.
  *Tests:* `spec/services/chat_sessions/fallback_runners_spec.rb`,
  `spec/services/chat_sessions/fallback_loop_spec.rb`,
  `spec/jobs/chat_sessions/process_message_job_spec.rb`,
  `spec/requests/chat_sessions_spec.rb`.
  *Code:* `ChatSessions::FallbackLoop#run_with_fallbacks`,
  `ChatSessions::FallbackRunners.for`,
  `ChatSessionsController#load_sidebar_data`.

- [x] **CHAT-API-007** — When a chat client is built for a z.ai direct-provider
  runner (`zai` or `zai_coding`), the system SHALL pass an output-token cap of
  16,384 as `max_output_tokens` on the `AgentHarness::Api::ChatTransport`
  request so GLM chat responses are not truncated into empty content by the
  transport's lower default; chat clients for other OpenAI-compatible
  providers SHALL omit the cap and keep the transport default.
  *Tests:* `spec/services/chat_sessions/build_llm_client_spec.rb`.
  *Code:* `ChatSessions::BuildLlmClient#openai_compatible_client`,
  `Runner::DIRECT_OUTBOUND_API_PROVIDERS`,
  `ChatSessions::BuildLlmClient::HttpClient#build_request`.

- [x] **CHAT-API-015** — When a MiniMax runner is used for API-mode chat, the
  system SHALL send OpenAI-compatible chat requests to MiniMax's `/v1` API
  endpoint, while preserving its Anthropic endpoint for CLI runner execution.
  *Test:* `spec/services/chat_sessions/build_llm_client_spec.rb`.
  *Code:* `Runner::DIRECT_OUTBOUND_API_PROVIDERS`,
  `ChatSessions::BuildLlmClient#openai_compatible_client`.

- [x] **CHAT-API-008** — When rendering the chat session show page
  (`GET /chat/:id` as HTML), the conversation panel's outer wrapper SHALL
  bound its height to the available viewport using `dvh` units, accounting
  for the panel's actual rendered offset from the top of the viewport
  (including layout chrome such as flash banners above `<main>`) so the inner
  `overflow-y-auto` region is the actual scroll container rather than the
  document. The bound SHALL be expressed as a **definite `height`**, not a
  `max-height`, and the wrapper SHALL NOT carry a `min-h-[70vh]` floor.
  A `max-height` leaves the wrapper's own height `auto` and therefore
  *indefinite*, so the percentage heights beneath it do not resolve: the
  shared conversation partial's `h-full` root collapses to its natural
  content height, overflows the `min-h-0 flex-1 overflow-hidden` wrapper,
  and the transcript is clipped mid-conversation with the message input
  unreachable and nothing scrollable. A definite `height` makes every
  descendant flex item definite, so `h-full` resolves and
  `[data-chat-target="container"]` becomes the real scroll region. The
  `70vh` floor is dropped because, against a definite height, `min-height`
  can only clamp the panel *taller* than the viewport it was just fitted
  to — re-creating the document-scroll failure it was meant to prevent —
  and the viewport-derived height already exceeds `70vh` on the desktop
  layout. The bound is required because the chat controller's
  `scrollToInput`, `scrollToTop`, and `handleScroll` (back-to-top visibility
  and auto-scroll tracking) only fire on `containerTarget.scrollTop`, which
  stays at 0 when the document scrolls instead of the intended container
  (#3459, follow-up to #3331; regression fixed in #3575).

  The offset SHALL be measured document-relative
  (`getBoundingClientRect().top + window.scrollY`), not viewport-relative. A
  viewport-relative reading understates the offset — clamping to `0` — whenever
  the page is already scrolled as the controller connects (a Turbo restoration
  visit, or a user who scrolls before JS boots), which sizes the panel a full
  viewport tall and hands the scroll role straight back to the document. The
  document offset is scroll-invariant, so the panel binds identically on every
  visit.
  *Tests:* `spec/requests/chat_sessions_spec.rb` ("height-bounds the chat
  panel …", "keeps the measured viewport height bound when the show page
  renders a flash banner", "uses a definite height rather than a max-height
  so the conversation's `h-full` root resolves", "gives the conversation's
  scroll wrapper a min-h-0 flex constraint (#3331)"),
  `spec/lib/chat_controller_node_harness_spec.rb`
  ("testUpdateViewportHeightIsScrollInvariant").
  *Code:* `app/views/chat_sessions/show.html.erb` (chat panel outer wrapper),
  `app/javascript/controllers/chat_controller.js#updateViewportHeight`.

- [x] **CHAT-API-009** — While the chat session show page's conversation
  panel is bound to the viewport (CHAT-API-008), the panel header SHALL stay
  compact enough to leave the transcript a usable share of the panel on the
  smallest supported mobile viewport, without making workspace recovery or
  configuration actions unreachable.

  The chat page is chat-first. The always-visible chrome on both the mobile
  (`<xl`) and the desktop (`xl+`) header SHALL be a single compact line:
  the session title (truncated, with the full title on hover) and a
  "Session details" disclosure toggle, with no badges, dropdowns, or
  buttons rendered outside a disclosure (#3925). Everything else — runner /
  model selectors, token-usage tile, archive / unarchive buttons, project
  links, the "Updated …" timestamp, the container-capability badge, and the
  title editing field — SHALL sit inside a single `Session details`
  `<details>` element that renders **closed in the server response** on
  both layouts. The redundant `Active` (chat-session status) and `Inline` /
  `Container` (chat-mode) badges SHALL NOT be rendered in the chat panel
  header; the chat list already shows active / idle / closed / archived
  state per row and the chat page itself has Active vs Archived tabs, so
  the header badge added no information.

  The workspace capability panel — whose cloned-repo list grows without
  bound — SHALL sit behind its own nested `Workspace` `<details>` disclosure
  inside `Session details`, on both headers. The outer `Session details`
  disclosure SHALL remain closed in the server response, so workspace content
  is not visible until the user expands session details. The nested Workspace
  disclosure SHALL render **open in the server response** for any session that
  has a workspace (`container_capability` other than `none`), and collapsed
  only for inline-only chats. When a live `capability_changed` broadcast
  *reveals* one of the actions inside the capability panel — i.e. the action
  transitions from hidden to shown — the controller SHALL unfold the Workspace
  `<details>` and every enclosing `<details>` through Session details, since
  un-hiding a control inside a closed disclosure chain reveals nothing; it
  SHALL NOT unfold the chain when it is hiding an action or when the action
  was already visible before the toggle, or same-state snapshot broadcasts
  (e.g. a `clone_manifest` rebroadcast that still carries
  `container_capability: "ready"`) would fight a user who intentionally
  collapsed the disclosure.

  Below `xl`, the page SHALL switch to a compact header pattern that keeps
  the transcript as the dominant region: the compact single-line chrome
  described above plus the `Session details` disclosure containing its nested
  `Workspace` disclosure. Runner / model selectors, title editing, token
  usage, archive controls, and the workspace's status and recovery action
  remain reachable inside `Session details`; the nested Workspace disclosure
  stays open by default for a non-inline session once its parent is expanded.
  On mobile, its potentially tall clone
  configuration and cloned-repository list SHALL sit in a nested, initially
  closed `Workspace options` disclosure so they remain reachable without
  consuming the transcript before the user asks for them. On a 390×844
  viewport with the panel viewport-bound and a
  visible mobile history toggle, the transcript region
  (`[data-chat-target="container"]`) SHALL retain at least 18rem of height
  and at least 45% of the panel height,
  and the document itself SHALL remain non-scrolling so the transcript
  stays the real scroll container.

  No `max-height` cap SHALL be applied to the desktop or mobile header:
  the always-visible chrome is a single compact line by design, so
  unbounded growth only happens when the user explicitly opens the
  `Session details` disclosure (and optionally its nested `Workspace`
  disclosure), and that is a user choice.
  Clipping content the user just chose to expand is worse than a
  temporarily shorter transcript, and collapsing it again reclaims the
  space.

  Without these bounds the header's runner/model controls, token bar, and
  workspace panel consume most of a viewport-bound panel and the transcript
  renders in a sliver too short to read (#3575, #3925).
  *Tests:* `spec/requests/chat_sessions_spec.rb` ("collapses the desktop
  session-details disclosure by default so the chat stays chat-first",
  "places runner/model/token-usage/archive controls inside the desktop
  session-details disclosure", "does not render the redundant
  Active/Inline status badges in the desktop chat header", "collapses the
  workspace disclosure for an inline-only chat", "nests an open desktop
  workspace disclosure inside closed session details when the chat has a
  workspace", "uses a compact mobile page header so the transcript remains
  usable"),
  `spec/system/chat_layout_spec.rb`,
  `spec/system/chat_workspace_reopen_spec.rb`,
  `spec/lib/chat_controller_node_harness_spec.rb`
  ("testStoppedCapabilityUnfoldsItsDisclosureChain",
  "testHiddenCapabilityActionLeavesDisclosureAlone",
  "testSameStateBroadcastLeavesDisclosureAlone").
  *Code:* `app/views/chat_sessions/show.html.erb` (panel header),
  `app/views/chat_sessions/_chat_panel.html.erb` (mobile + desktop
  header), `app/views/chat_sessions/_session_details.html.erb` (shared
  disclosure body), `app/javascript/controllers/chat_controller.js#toggleCapabilityActions`,
  `app/views/chat_sessions/_popup.html.erb` (established pattern).

- [x] **CHAT-API-020** — When a chat transcript renders a completed or
  otherwise non-pending tool call, it SHALL use a muted card silhouette with a
  visible left rail and WCAG AA light-mode summary text contrast, so it is
  distinguishable from assistant prose without reading its label. The treatment
  SHALL remain consistent while collapsed and expanded, including around the
  dark payload block. A pending confirmation SHALL retain its existing amber
  approval treatment as the transcript's loudest visual signal.
  *Tests:* `spec/views/chat_messages/tool_call_partial_spec.rb`.
  *Code:* `app/views/chat_messages/_tool_call.html.erb`.

- [x] **CHAT-API-021** — The global chat popup SHALL offer a "Keep Chat Open"
  control that toggles an account-scoped browser-local preference alongside its
  open state and active chat-session ID. When the preference is enabled and
  the popup is open, a subsequent full-page navigation SHALL restore the open
  popup and reload that same session so its persisted conversation remains
  available. When the preference is disabled, a subsequent full-page
  navigation SHALL leave the popup closed. When the user explicitly dismisses
  the popup, Paid SHALL persist the closed state without discarding its active
  session ID.
  *Tests:* `spec/lib/chat_popup_controller_node_harness_spec.rb`.
  *Code:* `app/javascript/controllers/chat_popup_controller.js`.

- [x] **CHAT-API-025** — When a user follows a same-origin navigation from a
  popup or full-page chat, Paid SHALL hand that chat session to the global
  popup and open it on the destination page, without changing the user's
  persistent "Keep Chat Open" preference. The navigation SHALL accept a
  normal link `href` or a `data-chat-navigate-url` value and SHALL preserve a
  URL fragment so the browser scrolls to the specified destination section.
  Assistant markdown SHALL retain root-relative Paid links and reject
  protocol-relative and unsafe-scheme URLs.
  *Tests:* `spec/lib/chat_controller_node_harness_spec.rb`,
  `spec/lib/chat_popup_controller_node_harness_spec.rb`,
  `spec/lib/chat_message_controller_node_harness_spec.rb`,
  `spec/services/chat_sessions/build_system_prompt_spec.rb`.
  *Code:* `app/javascript/controllers/chat_controller.js`,
  `app/javascript/controllers/chat_popup_controller.js`,
  `app/views/layouts/application.html.erb`,
  `app/javascript/lib/safe_markdown.js`,
  `app/services/chat_sessions/build_system_prompt.rb`.

- [x] **CHAT-API-010** — When a chat repo-read tool (`grep_repo`,
  `read_repo_file`, `list_repo_tree`, `search_issues`) resolves a GitHub
  client for a project, the system SHALL prefer the project's own credential
  (the GitHub App installation token when the project has an active
  installation, otherwise the project's active PAT) over the chatting user's
  personal token, and SHALL fall back to an active user token that covers the
  repo only when the project has no active credential or no usable client can
  be built for it. A single chatting user's personal GitHub API/Code Search
  quota SHALL NOT be preferred ahead of the project's own quota bucket for
  routine repo reads.
  Repository file reads SHALL return validated UTF-8 text that remains intact
  through JSON serialization, and reject binary or invalid UTF-8 content.
  *Tests:* `spec/mcp/tools/repo_read_client_resolver_spec.rb`,
  `spec/mcp/tools/read_repo_file_spec.rb`.
  *Code:* `Tools::RepoReadClientResolver#resolve`,
  `Tools::RepoReadClientResolver#resolve_project_client`,
  `Tools::RepoReadClientResolver#resolve_user_client`.

- [x] **CHAT-API-011** — When `get_pull_request_details` returns a pull request,
  the system SHALL include a sanitized `auto_merge` diagnostic object that
  exposes only project-scoped derived facts: the latest persisted
  merge-permission rejection/cooldown when present, otherwise the current
  mergeability and CI-check gate state when credentials permit. The payload
  SHALL NOT expose tokens, raw secrets, stack traces, or untrusted comment
  bodies.
  *Tests:* `spec/mcp/tools/get_pull_request_details_spec.rb`.
  *Code:* `Tools::GetPullRequestDetails#perform`,
  `PullRequests::AutoMergeStatus#call`.

- [x] **CHAT-API-012** — When chat guidance tells the model how to discover
  code in a repo (the default `base_identity` fallback, the seeded
  `chat.system_prompt` template, and the `grep_repo` tool description), the
  guidance SHALL name `read_repo_file` for file reads (never the stale
  `get_file_content` name), SHALL present `search_code` (Paid's knowledge
  base) as the first choice for code discovery, and SHALL describe `grep_repo`
  as GitHub-Code-Search-backed and rate-limit-sensitive, directing the model
  to it only when knowledge search is unavailable or stale, or when exact
  GitHub Code Search behavior is needed.
  *Tests:* `spec/services/chat_sessions/build_system_prompt_spec.rb`,
  `spec/mcp/tools/grep_repo_spec.rb`,
  `spec/services/prompts/sync_defaults_spec.rb`.
  *Code:* `ChatSessions::BuildSystemPrompt#base_identity`,
  `Tools::GrepRepo.description`, `db/seeds/prompts.rb`.

- [x] **CHAT-API-013** — When the chat agent loop advertises tool definitions
  for a session (`Tools::Registry.chat_definitions_for`), `grep_repo` SHALL
  remain in the advertised tool set (GitHub Code Search stays available as a
  fallback), but its advertised `description` SHALL be demoted with a
  fallback-only annotation steering the model toward `search_code` whenever
  the session's current project has `knowledge_status: "ready"`. Sessions with
  no current project, or whose project's knowledge base is not yet ready
  (`pending`, `collecting`, `failed`, or `stale`), SHALL see `grep_repo`'s
  plain, undemoted description. This keeps ordinary code-discovery calls on
  the knowledge-backed tool instead of the shared GitHub Code Search rate
  limit (#3392).
  *Tests:* `spec/mcp/tools/registry_spec.rb`, `spec/mcp/tools/grep_repo_spec.rb`,
  `spec/mcp/tools/base_tool_spec.rb`.
  *Code:* `Tools::Registry.chat_definition_for`, `Tools::BaseTool.description_for`,
  `Tools::GrepRepo.description_for`, `Tools::GrepRepo.knowledge_ready?`.

- [x] **CHAT-API-014** — When a chat send is rejected because the session or
  account hit its configured chat token limit (`ChatSessions::CheckTokenLimit`),
  the system SHALL persist a system-role `ChatMessage` explaining which limit
  was reached (session vs. monthly), the used/allowed token counts when known,
  and what to do next — a new chat session or an administrator limit increase
  for a session limit; an explicit note that a new session will NOT help for a
  monthly limit, since the limit resets on the account rather than the
  session. This message SHALL render as a persistent, non-collapsed notice
  (not folded into the collapsible system-prompt disclosure) so it stays
  visible across a reload, unlike the transient status-line text. The
  rejection SHALL be raised before `persist_user_message`, so the user's own
  rejected text is never written to history — the client is responsible for
  restoring the unsent text into the input.

  Both delivery paths SHALL surface the same structured detail
  (`limit_type`, `limit`, `used`) alongside the persisted message: the
  ActionCable/background-job path (`ChatSessions::ProcessMessageJob`)
  broadcasts the persisted message as `message_created` and a `error` event
  carrying the structured fields; the SSE/JSON request path
  (`ChatMessagesController`) emits the same `message_created` SSE event and
  returns a `422` JSON body carrying the structured fields for the JSON path.
  *Tests:* `spec/services/chat_sessions/check_token_limit_spec.rb`,
  `spec/services/chat_sessions/token_limit_error_message_spec.rb`,
  `spec/services/chat_sessions/send_message_spec.rb`,
  `spec/models/chat_message_spec.rb`,
  `spec/jobs/chat_sessions/process_message_job_spec.rb`,
  `spec/requests/chat_messages_spec.rb`, `spec/requests/chat_sessions_spec.rb`,
  `spec/lib/chat_controller_node_harness_spec.rb`.
  *Code:* `ChatSessions::CheckTokenLimit`, `ChatSessions::TokenLimitErrorMessage`,
  `ChatSessions::SendMessage#check_token_limit!`, `ChatMessage#token_limit_error?`,
  `ChatSessions::ProcessMessageJob`, `ChatMessagesController#write_sse_tool_event`,
  `app/views/chat_messages/_token_limit_error.html.erb`,
  `app/javascript/controllers/chat_controller.js#restorePendingContent`.

- [x] **CHAT-API-016** — When an assistant chat response starts with a
  `<think>…</think>` reasoning block, the transcript SHALL show only the
  answer after that block, both during streaming and after reload. It SHALL
  keep the original message content stored and continue escaping other HTML.
  *Tests:* `spec/models/chat_message_spec.rb`,
  `spec/lib/chat_message_controller_node_harness_spec.rb`.
  *Code:* `ChatMessage#display_content`,
  `app/views/chat_messages/_bubble.html.erb`,
  `app/javascript/controllers/chat_message_controller.js`.

- [x] **CHAT-API-017** — When every configured runner for a chat session (the
  primary runner and all fallbacks from CHAT-API-006) is exhausted by a
  provider rate limit, the system SHALL record the recovery time on the
  session, persist a durable system-role `ChatMessage` explaining the pause
  and whether it will resume automatically, and — once that recovery time has
  elapsed — automatically resend the unanswered message and resume normal
  operation without user intervention, unless the account has disabled
  automatic resumption via `TenantSetting#chat_auto_resume_rate_limited`
  (default enabled). A session whose retried resend still hits a rate limit
  SHALL be re-paused with the new recovery time rather than left stuck
  forever. When the retried resend exhausts its fallbacks with another
  `AgentHarness::Error`, the system SHALL persist a durable provider-failure
  notice rather than silently clearing the pending session state; it SHALL
  not treat authentication or configuration failures as rate limits eligible
  for automatic retry.
  *Tests:* `spec/models/chat_session_spec.rb`,
  `spec/models/chat_message_spec.rb`,
  `spec/models/tenant_setting_spec.rb`,
  `spec/services/chat_sessions/mark_rate_limited_spec.rb`,
  `spec/services/chat_sessions/fallback_loop_spec.rb`,
  `spec/services/chat_sessions/provider_error_notice_spec.rb`,
  `spec/services/chat_sessions/record_provider_error_spec.rb`,
  `spec/services/chat_sessions/resume_rate_limited_spec.rb`,
  `spec/jobs/chat_sessions/process_message_job_spec.rb`,
  `spec/jobs/chat_sessions/resolve_tool_call_job_spec.rb`,
  `spec/jobs/chat_sessions/resume_rate_limited_job_spec.rb`,
  `spec/jobs/chat_sessions/auto_resume_rate_limited_sweep_job_spec.rb`,
  `spec/requests/tenant_configurations_spec.rb`.
  *Code:* `ChatSession#mark_rate_limited!`, `ChatSession#rate_limited?`,
  `ChatSession#auto_resume_rate_limited?`, `ChatSession.rate_limited_due`,
  `ChatSessions::MarkRateLimited`, `ChatSessions::ResumeRateLimited`,
  `ChatSessions::RecordProviderError`, `ChatSessions::ProviderErrorNotice`,
  `ChatSessions::RateLimitPauseMessage`, `ChatMessage#rate_limit_paused?`,
  `ChatMessage#provider_error_notice?`,
  `app/views/chat_messages/_rate_limit_paused.html.erb`,
  `app/views/chat_messages/_provider_error_notice.html.erb`,
  `ChatSessions::ProcessMessageJob`, `ChatSessions::ResolveToolCallJob`,
  `ChatSessions::ResumeRateLimitedJob`,
  `ChatSessions::AutoResumeRateLimitedSweepJob`,
  `TenantSetting#chat_auto_resume_rate_limited`.

- [x] **CHAT-API-021** — When a user clicks the copy button rendered next to
  a fenced code block in a chat reply, the system SHALL write the code
  block's plain text to the system clipboard. On success the button SHALL
  display a transient `Copied` indicator and revert to its original label.
  When the modern Clipboard API is unavailable (insecure context, sandboxed
  iframe, missing permission, missing implementation) or its promise rejects,
  the system SHALL fall back to `document.execCommand("copy")` against a
  temporary `textarea`. When both copy paths fail, the button SHALL display
  `Copy failed` and the underlying error SHALL be surfaced via the browser
  console so a developer can diagnose it — the click SHALL NOT be a silent
  no-op (#4070).
  *Tests:* `spec/lib/chat_message_controller_node_harness_spec.rb`.
  *Code:* `app/javascript/controllers/chat_message_controller.js#copyCode`,
  `app/javascript/controllers/chat_message_controller.js#writeToClipboard`,
  `app/javascript/controllers/chat_message_controller.js#legacyCopy`,
  `app/javascript/controllers/chat_message_controller.js#decorateCodeBlocks`.

- [x] **CHAT-API-023** — When a streaming assistant turn ends without a
  persisted `message_created` replacing its in-flight bubble — a provider
  error, a rate-limit pause, a write-tool confirmation pause whose streamed
  text was narration rather than the final answer, or an ActionCable
  disconnect — the client SHALL remove that bubble rather than leave it as a
  frozen, never-persisted partial at the transcript tail. On reconnecting
  after a disconnect that interrupted an in-flight turn, the client SHALL
  fetch every chat message persisted after the last one it rendered and
  replay each through the same rendering path a live broadcast uses, so the
  transcript converges on the persisted rows instead of silently missing a
  turn that completed or progressed during the gap. The "Jump to latest"
  anchor (CHAT-SCROLL-001) SHALL exclude any such in-flight streaming bubble,
  since it is not yet persisted and can vanish or be rewritten out from under
  the user; it SHALL fall back to the last persisted assistant response, or
  to the bottom of the transcript if none exists yet.
  A write-tool confirmation broadcast SHALL include its originating stream ID,
  so the client can associate the pause with — and remove — only that turn's
  in-flight bubble.
  *Tests:* `spec/lib/chat_controller_node_harness_spec.rb`
  (`testDisconnectMidStreamRemovesOrphanedBubbleWithContent`,
  `testErrorMidStreamRemovesOrphanedBubbleWithContent`,
  `testToolConfirmationRemovesOrphanedBubbleWithContent`,
  `testAnchorSelectionExcludesTrailingStreamingBubble`,
  `testAnchorSelectionReturnsNullWithOnlyAStreamingBubble`,
  `testHandleConnectedTriggersResyncWhenResumingATurn`,
  `testHandleConnectedSkipsResyncOnStableConnection`,
  `testResyncTranscriptReplaysMessagesSinceLastRenderedId`,
  `testResyncTranscriptReplaysEveryPage`,
  `testResyncTranscriptNoOpsWithNothingRenderedYet`,
  `testLastRenderedMessageIdReturnsHighestId`,
  `testMessageChunkRearmsTrackingForAnUntrackedStream`,
  `testMessageChunkForTheTrackedStreamLeavesTrackingUnchanged`),
  `spec/requests/chat_sessions_spec.rb` (`GET /chat/:id/recent_messages`),
  `spec/jobs/chat_sessions/process_message_job_spec.rb`
  (`broadcasts message_complete with nil tokens when a write tool pauses`).
  *Code:* `app/javascript/controllers/chat_controller.js#removePendingAssistantMessage`,
  `#handleMessageComplete`, `#handleMessageToolConfirmation`, `#handleError`,
  `#handleConnected`, `#resyncTranscript`, `#fetchRecentMessages`,
  `#lastRenderedMessageId`, `#lastAssistantTextResponse`, `#handleMessageChunk`,
  `ChatSessionsController#recent_messages`.

- [x] **CHAT-API-024** — When two or more consecutive persisted or live
  transcript rows are non-pending tool calls or results, the transcript SHALL
  render them in one initially closed, low-contrast disclosure with a count
  summary. Its expanded contents SHALL retain each existing individual,
  initially closed tool card and its current styling. A pending confirmation,
  a non-tool row, or a token-limit, rate-limit, provider-error, or pending-
  confirmation notice SHALL end the run; pending confirmation cards SHALL
  remain standalone, open, and retain their amber Approve/Deny treatment. A
  paginated persisted transcript SHALL retain one maximal disclosure for a
  leading tool run without hydrating beyond the fixed message page size.
  Earlier cards SHALL load in authorized, bounded pages inside that disclosure
  on explicit request; the summary SHALL label its loaded count as shown while
  more remain. Outer pagination SHALL move before the whole leading run without
  omitting any card from inner history. Pending cards and notices SHALL remain
  run boundaries in both paths. Live append, resolution, fallback cleanup and
  history insertion SHALL keep the loaded-card summary accurate. A
  runner-fallback cleanup SHALL remove an emptied live disclosure together with
  its stale cards. Grouping SHALL NOT make tool cards eligible as "Jump to
  latest" response anchors. When a user resolves a pending confirmation that
  sat standalone after a tool run, the now-non-pending card SHALL merge into
  the preceding group (or wrap with a preceding single non-pending tool card)
  so the live view matches the persisted, maximal-disclosure rendering after
  a reload (#4270).
  *Tests:* `spec/requests/chat_tool_history_spec.rb`,
  `spec/system/chat_tool_history_spec.rb`,
  `spec/views/chat_messages/tool_call_partial_spec.rb`,
  `spec/requests/chat_sessions_spec.rb` (`GET /chat/:id/older_messages`),
  `spec/lib/chat_controller_node_harness_spec.rb`
  (`testConsecutiveLiveToolCardsShareCollapsedGroupAndFallbackRemovesIt`,
  `testResolvedToolCardMergesIntoPrecedingGroup`,
  `testResolvedToolCardMergesWithPrecedingSingleCard`),
  `spec/lib/chat_controller_node_harness_spec.rb` (existing
  `lastAssistantTextResponse` anchor tests).
  *Code:* `ChatSessions::LoadToolHistory`, `ChatSessionsController#tool_history`,
  `ChatSessionsHelper#each_chat_transcript_segment`,
  `#chat_tool_run?`, `app/views/chat_sessions/_conversation.html.erb`,
  `app/views/chat_sessions/_older_messages.html.erb`,
  `app/views/chat_messages/_tool_call_group.html.erb`,
  `app/javascript/controllers/chat_controller.js#appendToolCard`,
  `#mergeResolvedCardIntoAdjacentRun`.

- [x] **CHAT-API-027** — When rendering the full HTML chat page, the system
  SHALL return the selected session's bounded transcript and composer without
  materializing more than the fixed message page size, including when its first
  visible segment belongs to a longer tool run. Earlier tool-history reads
  SHALL enforce that same limit and session authorization. The system SHALL
  return that transcript without
  synchronously loading sidebar history or new-session setup. It SHALL load
  those sidebar concerns in a lazy, independently authorized frame while
  preserving active-session pinning, active/archived pagination, and the
  existing mobile and desktop sidebar controls. Until the lazy frame has
  supplied the new-session dialog, each visible New Chat control SHALL be
  disabled with a loading affordance; it SHALL become actionable after that
  dialog arrives. When the mobile drawer begins hidden, the client SHALL
  request the sidebar frame without waiting for that drawer to open; a visible
  desktop sidebar SHALL retain visibility-based lazy loading. Sidebar preview lookup SHALL
  project at most the display-sized prefix of the first non-system message,
  ordered by creation time, and SHALL not cache a mutable transcript or an
  authorization decision; a created or changed message SHALL therefore be
  reflected by the next sidebar response.
  *Tests:* `spec/requests/chat_sessions_spec.rb`,
  `spec/helpers/chat_sessions_helper_spec.rb`,
  `spec/lib/chat_session_list_controller_node_harness_spec.rb`,
  `spec/requests/chat_tool_history_spec.rb`,
  `spec/system/chat_tool_history_spec.rb`.
  *Code:* `ChatSessionsController#show`, `#sidebar_page`, `#tool_history`,
  `ChatSessions::LoadToolHistory`,
  `#load_sidebar_data`, `ChatSession.with_preview_content`,
  `app/views/chat_sessions/_sidebar.html.erb`,
  `app/views/chat_sessions/_sidebar_content.html.erb`.
