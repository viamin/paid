---
parent: PAID
prefix: CHAT-API
---

# Low-Level Design: API-Mode Interactive Chat

> Companion to the high-level design (`docs/high-level-design.md`). This
> segment backfills brownfield LID coverage for the shipped API-mode portion of
> [RDR-028](../../rdrs/RDR-028-interactive-chat.md).

## Purpose

Paid ships an interactive chat surface for account-scoped and optionally
project-scoped conversations that run through API-backed LLM calls, persist the
conversation as `ChatSession`/`ChatMessage` records, stream progress to the
browser, execute read-only MCP tools inline, and pause write tools for human
confirmation.

This segment covers the behavior that is implemented today for the inline/API
path:

- chat session creation, listing, and detail routes
- persisted conversation messages
- JSON, SSE, and ActionCable streaming surfaces
- tool-call orchestration for read-only and write tools
- token usage attribution and surfaced totals
- write-tool pause/resume behavior in the chat loop

## Scope Boundary

This segment is intentionally limited to the shipped API-mode behavior from
RDR-028. Workspace/container mutation mode and proposed native workspace-agent
turn execution are **not** covered here as shipped behavior.

- Background workspace provisioning, capability upgrades, reopen flows, clone
  manifests, and container-only mutation tools belong to
  `docs/intent/containerized-multi-repo-chat/`,
  `docs/intent/chat-container-provisioning/`, and
  `docs/intent/chat-session-reopen/` under RDR-037.
- Per-tool execution guards that require `confirmed: true` for specific
  mutating tools belong to `docs/intent/chat-tool-confirmation/`.
- Proposed runner-CLI turns in a persistent workspace, including their mode,
  credential, fallback, and native-tool authority, belong to
  `docs/intent/workspace-agent-chat/` under RDR-064. They are not a fallback
  for this API-mode segment.
- The normalized transport, optional supporting persistence, request
  attempts, and evidence-based loop-delegation boundary belong to
  `docs/intent/api-conversation-delegation/` under RDR-072. Its shipped
  transport (viamin/paid#4016) now carries API-key chat requests for this
  segment, while the RDR-028 loop and confirmation authority described here
  remain retained and unchanged.
- The `/api/v1` mobile surface (`docs/intent/mobile-api/`) reuses this
  segment's JSON payload shapes and SSE event catalog verbatim; this
  segment remains the normative owner of both, and the mobile specs extend
  rather than replace the CHAT-API-* claims.

The API-mode chat loop may still accept legacy `mode=workspace` inputs for
backward compatibility, but that compatibility shim is not evidence that the
workspace/container behavior from RDR-028 shipped here; it is only a route into
the RDR-037 capability model.

## Existing Foundations

The implemented behavior builds on:

- account-scoped chat persistence (`ChatSession`, `ChatMessage`)
- account/project authorization via Pundit policies
- `agent_harness` chat clients constructed through `ChatSessions::BuildLlmClient`
  and executed through `ChatSessions::IsolatedTransport` in a disposable text
  container; Rails retains only the protocol relay and application authority.
- Paid MCP tool definitions in `Tools::Registry`
- per-request token accounting in `TokenUsageTracker`

## Chat-first page loading

The full-page chat response renders the selected session's bounded transcript
and composer before requesting sidebar history or the new-session form. The
sidebar is a lazy Turbo frame whose scoped request loads the current filter,
pagination cursor, active-session pinning, and new-session runner/project
choices independently. The selected session ID is an input to the sidebar
request only; the request resolves it through the normal policy scope and
does not cache authorization decisions.

New-chat controls remain visible before the lazy frame finishes, but are
disabled with a loading indicator until that frame supplies their dialog. This
keeps the chat-first response bounded without presenting an enabled control
whose action has no modal target. Because the mobile drawer starts hidden, its
controller requests the scoped sidebar frame when the page becomes usable;
desktop retains Turbo's visibility-based lazy loading.

### Personal unstarted-chat drafts

A personal full-page chat draft is a visible conversation created by a user
with no user message and no title. At most one such draft may exist per user.
Concurrency checks publish account/user fixtures before starting workers and
establish normal tenant context on each worker connection. Readiness waits are
bounded so fixture or tenant failures cannot leave a test waiting forever.
The database owns that invariant through a partial unique index, so concurrent
page loads cannot create duplicates. The migration that establishes the index
releases discarded drafts' workspace resources before deleting them. Archived
drafts are outside the invariant — an archived blank draft releases the one-draft slot instead of
holding it, because an archived session can never accept the first user
message that would mark it started; closed and idle blank drafts remain
reusable so idle cycles do not accumulate a new blank item per visit.
Restoring an archived blank draft discards the newer blank draft first,
keeping exactly one while preserving the session the user chose to restore.
Creation and blank-draft restoration serialize on the creator record, so a
restore either discards a draft created first or is reused by a create that
waited for the restore.
If a rolling-deploy writer attaches dependent records to a duplicate before
cleanup, the migration marks that session started instead of deleting work or
failing on its foreign-key references.
If that unique index is left invalid after an interrupted build, a repair
migration first marks referenced drafts started, then archives only surplus closed blank sessions with no user content or
workspace resources, then rebuilds the index while chat writes are blocked.
The repair locks candidate draft rows before checking dependent records so a
concurrent message cannot attach after the safety check. It bounds lock
acquisition and index rebuild time so a busy database
fails the migration rather than holding chat writes indefinitely.
Archiving preserves those sessions for inspection and keeps an active or idle
draft ahead of a closed one, otherwise the newest blank session. An unexpected
second active or content-bearing duplicate stops the
repair for manual review.
Chat creation recovers a unique-index
conflict by returning the committed draft. A configuration-free page load
leaves that draft unchanged; an explicit create configuration is applied to
the reusable draft so project, runner, model, prompt, approval, metadata, and
container choices are not discarded. Persisting the first user message marks
the session started and generates its title, releasing the user to create a
later draft. Inbox and exploration chats are outside this personal-draft rule
because their dedicated identity constraints define their lifecycle.

Sidebar cards receive the first non-system message through a correlated lookup
that projects only the display-sized prefix. The lookup remains live rather
than caching transcript data, so message creates and updates are immediately
visible on the next sidebar response without cache invalidation risk. The
existing `(chat_session_id, created_at)` message index bounds each lookup's
ordered first-row seek; no mutable transcript or authorization result is
cached. The visible-sidebar partial index on `(account_id, updated_at DESC,
id DESC)` matches the account-scoped, non-archived ordering and cursor scan;
the archived path remains bounded by its page limit rather than adding an
index for a less frequent filter.

Initial and older transcript pages materialize at most the fixed message page
size. If a page begins inside a tool run, one maximal disclosure retains that
run's identity while earlier tool cards load in bounded pages inside it through
an explicit Load earlier tool actions link. Its summary counts loaded cards and
labels that count as shown while more remain. Outer transcript pagination moves
before the whole leading run, so it cannot duplicate that disclosure; every
omitted tool card remains reachable through its inner history link. Boundary
metadata uses scoped aggregate queries rather than hydrating omitted messages.
History reads apply the same session authorization, notice and pending-card
boundaries as transcript reads. Reconnect recovery keeps its bounded cursor.

## Current State

### Chat sidebar updates

The chat sidebar paginates the non-archived sessions visible to the user,
including sessions whose runtime status is idle or closed. Selecting a
different conversation changes only the selected row; it does not remove the
previous conversation. Session
updates publish one prepend stream event to the active or archived list. Turbo
uses the card ID to replace an existing direct child, so an update cannot leave
the row absent between separate remove and prepend events during navigation.
The sidebar controller removes older copies from nested lazy pagination frames
after a prepend or frame render, since Turbo only deduplicates direct children
of the prepend target. The newest card remains in the first page.
Moving a session between the active and archived lists also removes its card
from the old list and restores that list's empty state when appropriate.

An expired inline chat with no user message remains in history as a closed,
resumable session. Automatic expiry does not treat a blank conversation as an
explicit request to discard it. The idle reaper checks the session again under
a row lock before closing it. Explicit Close still removes a blank chat. If a
browser follows a stale full-page chat link to a missing or inaccessible
session, the page returns to chat with a generic notice; JSON and embedded
requests retain their not-found response.

### Managed free-model chat pool

`FreeModels::SelectChatModel` selects concrete OpenRouter models for runners
using `model_policy: "free"`. The existing daily `FreeModels::SyncJob` supplies
the catalog; selection queries that catalog at each client build. Eligible
models are active, unexpired, synced and free, support tools and text output,
and meet `QualityFilter`'s 128,000-token minimum. Routing aliases under
`openrouter/`, operator-disabled rows, below-quality-bar rows, project-excluded
models, disallowed upstream providers, and runner-rate-limited models are
excluded. An eligible session model is retained for continuity; otherwise the
highest catalog capability score wins, with model ID as the deterministic tie
breaker. Empty pools raise `LlmClientConfigurationError`; paid defaults and
automatic routers are never substitutes. The selected model is reported by
the client and response and saved on API sessions without mutating the runner's
agent-run tier mappings.

API client construction, fallback selection, and chat-only runner tests share
the selector. Mixed agent/chat runner tests retain the agent tier test
behavior. Free chat selection is separate from automatic retry: existing chat
runner fallback and rate-limit handling remain in force.

All attached primary and reference projects constrain the pool. API clients
revalidate selection before every request, including follow-up tool rounds,
so newly attached project context cannot bypass those restrictions. The current
agent-harness API transport cannot transmit OpenRouter data-collection/ZDR
options: managed free API chat therefore rejects confidential and restricted
context before transmission with an actionable configuration error. The shared
selector applies the same rejection to free `pi` and `omp` runners regardless
of transport, because they cannot enforce that routing. Empty or
privacy-incompatible free pools and non-free runners without a resolvable Low
tier are excluded from fallback candidates so a later configured runner
remains reachable. Broader container lifecycle and
mutation behavior are owned by the RDR-037 chat segments.

The API-mode chat surface is implemented and exposed across both HTML and API
entry points.

### Curated paid chat tiers

API-key chat presents and resolves a bounded Low, Medium, and High policy,
rather than exposing every catalog row or relying on a hard-coded provider
fallback. The shared resolver applies catalog activity, operator state, tool
support, agent-harness compatibility, and fresh runner/account availability
evidence.
OpenAI resolves Low/Medium/High to GPT-5.6 Luna/Terra/Sol. Automatic tier
selection is a preference: Low orders Low, Medium, High; Medium orders Medium,
Low, High; High orders High, Medium, Low. Every candidate still passes catalog,
operator, tool, transport/auth, availability, privacy, budget, project-policy,
permission, and free-policy gates before ordering. Requested selection and
effective runner/model/tier are recorded separately with a substitution reason.
Explicit session models are attempted exactly as selected; a failure can enter
configured provider fallback, which resolves an eligible model on its alternate
runner without overwriting the saved preference. An ambiguous legacy stored
model is treated conservatively as explicit.

What ships today:

- The global chat popup stores its open/closed state, active session ID, and
  an explicit "Keep Chat Open" preference in account-scoped local storage.
  A full-page navigation restores the same persisted conversation only while
  that preference is enabled; otherwise the popup starts closed. Explicit
  dismissal persists closed without discarding the selected session.
- A same-origin navigation initiated from either chat surface explicitly hands
  its active session to the global popup for the destination load. Chat links
  may use their normal `href` or a `data-chat-navigate-url` value; the browser
  performs a full-page navigation so a URL fragment scrolls to the requested
  destination element. This one-navigation handoff does not silently enable
  the user's persistent "Keep Chat Open" preference.
- Assistant markdown may render root-relative Paid links, but never
  protocol-relative or arbitrary schemes. These links use the same navigation
  handoff, and may include a fragment identifier for a relevant destination
  section.
- API sessions default to inline-only (`container_capability: none`); a
  capability request is a handoff to the RDR-037 workspace lifecycle, not
  behavior shipped by this RDR-028 coverage
- `ChatMessagesController` supports JSON and SSE request/response flows
- `ChatChannel` plus `ChatSessions::ProcessMessageJob` support ActionCable
  progress events for the browser UI. The client's in-flight streaming bubble
  is torn down deterministically on every terminal event
  (`message_complete`, `message_tool_confirmation`, `error`) rather than only
  when a persisted `message_created` happens to have replaced it first, so a
  provider error, a rate-limit pause, or a tool-confirmation pause never
  leaves stale streamed text stranded at the transcript tail. On reconnect
  after a disconnect that interrupted an in-flight turn, the client fetches
  (`ChatSessionsController#recent_messages`) and replays everything persisted
  after the last message it rendered, so broadcasts lost during the gap are
  recovered instead of leaving the transcript missing a turn
- ActionCable and SSE chunk events carry a stream-local, monotonically
  increasing sequence. The browser appends only contiguous chunks for its
  active stream; it discards a transient bubble on a duplicate or gap and
  relies on the persisted message render as the authoritative transcript.
  Terminal and error events likewise remove any remaining transient bubble.
- `ChatSessions::AgentLoop` executes read-only tools inline and persists
  pending write-tool confirmations without letting the model self-authorize
  mutations
- `ChatSessions::ResolveToolCall` atomically resolves pending confirmations and
  resumes the loop only when the final pending confirmation has been settled
- rate-limited sessions are resumed by a maintenance sweep after their recorded
  reset time; a renewed rate limit records the new reset time, while another
  provider error creates a durable transcript notice and requires a user to
  correct the runner configuration or resend rather than retrying a permanent
  authentication or configuration failure indefinitely
- `ChatSessions::BuildLlmClient` raises the OpenAI-compatible transport
  `max_tokens` cap to 16,384 for direct-provider z.ai chat runners so GLM
  responses are not truncated by the transport default
- chat-advertised tool schemas keep an OpenAI-compatible root object. Tool
  descriptions may express individual property constraints, but alternative
  argument combinations are enforced by the Paid tool's argument validation
  rather than a root composition keyword that OpenAI rejects.
  Review requests through `trigger_agent_run` select an existing pull request
  using `issue_id`; the run retains that record and its repository PR number.
  Missing or ordinary-issue targets fail before activation or queueing. A
  blocking run of any goal attached by issue or PR number rejects a review
  before activation, matching queue admission's worktree protection. Existing
  active-run indexes remain the same-goal race backstop.
- the transcript hides leading `<think>` reasoning blocks from assistant
  messages during streaming and on reload while retaining the original
  content and escaping ordinary HTML
- consecutive non-pending tool calls render inside one closed, low-contrast
  transcript disclosure so multi-step tool activity is skimmable; expanding it
  preserves the existing muted left-railed individual cards. Pending
  confirmations never join a group and retain their amber approval treatment
  as the transcript's strongest signal. A leading run remains one maximal
  disclosure across pagination while its earlier cards load inside it on demand;
  neither initial rendering nor a history page hydrates an entire long run
- MiniMax chat uses its OpenAI-compatible `/v1` endpoint; CLI runners retain
  the configured Anthropic endpoint
- token usage for chat turns is recorded on `token_usages` and surfaced back
  through the chat UI/API totals
- `Tools::RepoReadClientResolver` resolves repo-read tool calls (`grep_repo`,
  `read_repo_file`, `list_repo_tree`, `search_issues`) against the project's
  own GitHub credential first (App installation token, or PAT when the
  project has no installation), falling back to the chatting user's active
  token only when the project has no usable credential — so a single chatting
  user's personal GitHub Code Search/rate-limit quota is not exhausted ahead
  of the project's own quota bucket
- Repository file reads label validated decoded text as UTF-8 before returning
  it, so Unicode documentation survives JSON tool-result serialization.
- `get_pull_request_details` includes a sanitized `auto_merge` section that
  exposes only project-scoped diagnostic facts about the latest known
  auto-merge state. Persisted merge-permission cooldown state is preferred
  when present, and current PR mergeability / check status are used as a
  fallback when no persisted attempt history exists.
- the default chat guidance (`ChatSessions::BuildSystemPrompt#base_identity`
  fallback, the seeded `chat.system_prompt` template, and the `grep_repo`
  tool description) directs repo code discovery to `search_code` (Paid's
  knowledge base) first, `read_repo_file` when the path is known, and
  `grep_repo` only when knowledge search is unavailable or stale, or when
  exact GitHub Code Search behavior is required — `grep_repo` is backed by
  GitHub Code Search and spends its small code_search rate-limit bucket, so
  routine chat exploration must not exhaust it (#3391).
- `Tools::Registry.chat_definition_for` calls each tool class's
  `description_for(session:)` hook (default: the static `description`) when
  building chat-advertised tool definitions, so a tool's framing can shift
  with session/project state without hiding it. `grep_repo` uses this to
  demote its own description to a fallback-only note once the session's
  current project has a ready knowledge base, steering the model to
  `search_code` for ordinary code discovery instead of exhausting shared
  GitHub Code Search rate limits (#3392).

## What this is not

- **Not workspace/container mutation behavior.** That shipped behavior is owned
  by the RDR-037 chat segments, not this RDR-028 brownfield backfill.
- **Not tool-specific authorization semantics.** Those remain in the individual
  tool segments such as `chat-tool-confirmation`.
- **Not unrestricted cross-project execution.** Every chat/tool path remains
  account-scoped and Pundit-checked.
