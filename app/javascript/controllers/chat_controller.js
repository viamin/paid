import { Controller } from "@hotwired/stimulus"
import consumer from "../channels/consumer"

export default class extends Controller {
  static targets = ["backToTop", "stickyJumpToLatest", "container", "messages", "input", "status", "progress", "progressText", "typingIndicator", "tokenUsage", "capabilityBadge", "capabilityPanel", "capabilityLabel", "capabilityIcon", "capabilityRepos", "starterQuestions"]
  static values = { accountId: Number, sessionId: Number }

  connect() {
    this.autoScroll = true
    this.streaming = false
    this.disconnectedMidTurn = false
    this.currentStreamId = null
    this.expectedStreamSequence = 1
    this.ignoredStreamIds = new Set()
    this.userTurnRendered = false
    this.pendingContent = null
    this.currentAttemptToolCards = []
    this.scrollAnimationId = null
    this.initialJumpAnimationId = null
    this.boundUpdateViewportHeight = () => this.updateViewportHeight()

    this.subscription = consumer.subscriptions.create(
      { channel: "ChatChannel", session_id: this.sessionIdValue },
      {
        connected: () => this.handleConnected(),
        disconnected: () => this.handleDisconnected(),
        rejected: () => this.handleRejected(),
        received: (data) => this.handleEvent(data)
      }
    )

    window.addEventListener("resize", this.boundUpdateViewportHeight)
    this.updateViewportHeight()
    this.handleScroll()
    // Land the user on the top of the last assistant response on a forward
    // navigation so they don't have to scroll or click "Jump to input" to
    // catch up on the latest answer. Restoration visits recover the saved
    // transcript position instead, because Turbo restores only document
    // scroll and would otherwise show the oldest messages (#4174).
    // chat-message controllers connect after this controller in document
    // order and synchronously render markdown, which can move the response
    // anchor. Wait one frame to measure the final transcript layout.
    this.initialJumpAnimationId = requestAnimationFrame(() => {
      this.initialJumpAnimationId = null
      this.jumpToLatestResponseOnLoad()
    })
  }

  disconnect() {
    this.rememberTranscriptScrollPosition()
    this.subscription?.unsubscribe()
    window.removeEventListener("resize", this.boundUpdateViewportHeight)
    if (this.scrollAnimationId) cancelAnimationFrame(this.scrollAnimationId)
    if (this.initialJumpAnimationId != null) cancelAnimationFrame(this.initialJumpAnimationId)
  }

  // A dropped/rejected connection mid-turn strands the streaming lock: the
  // terminators that normally release it (message_complete / error /
  // message_tool_confirmation) travel over the socket we just lost, so any
  // emitted during the gap are gone. Without recovery, `sendMessage` no-ops
  // forever (it guards on `streaming`) and the only escape is a page reload.
  // Reset on disconnect/reconnect/reject so the input recovers. No-op when no
  // turn is in flight, so stable connections and the initial connect — where
  // dispatching chat:idle would also auto-focus the textarea — are unaffected.
  handleConnected() {
    // handleDisconnected() always runs before a real reconnect's connected()
    // callback, and it already reset `this.streaming` to false via
    // resetStreamingState(). Reading `this.streaming` here would therefore
    // always see false, so the gap-recovery resync below would never fire —
    // the "was a turn in flight when we dropped" signal has to survive that
    // earlier reset. disconnectedMidTurn carries it across the gap.
    const resuming = this.disconnectedMidTurn
    this.disconnectedMidTurn = false
    this.resetStreamingState()
    this.setStatus("Connected")
    // resetStreamingState tears down any orphaned streaming bubble, but a gap
    // wide enough to drop the connection can also drop the terminal broadcast
    // (message_created / message_complete / error) entirely — those travel
    // over the socket we just lost. Only resync when a turn was actually in
    // flight, so a stable connection's initial connect stays a no-op.
    if (resuming) this.resyncTranscript()
  }

  handleDisconnected() {
    this.disconnectedMidTurn = this.streaming
    this.resetStreamingState()
    this.setStatus("Disconnected")
    if (this.disconnectedMidTurn) this.showProgress("Connection lost. Checking response status…")
  }

  handleRejected() {
    this.resetStreamingState()
    this.setStatus("Subscription rejected")
    this.showProgress("Connection unavailable. Reload to check the response.")
  }

  resetStreamingState() {
    if (!this.streaming) return

    this.removePendingAssistantMessage()
    this.streaming = false
    this.currentStreamId = null
    this.currentAttemptToolCards = []
    this.toggleTyping(false)
    this.dispatchChatState("chat:idle")
  }

  // @spec CHAT-API-023
  // Replays any messages persisted while the connection was down, through the
  // same handleMessageCreated path a live broadcast uses, so the transcript
  // converges on the persisted rows instead of silently missing a turn that
  // completed (or progressed) during the gap (#4225). No-ops when there is
  // nothing rendered yet to resync from (e.g. the gap covers the session's
  // very first message) — a full reload remains the backstop for that case.
  resyncTranscript() {
    if (!this.hasMessagesTarget) return

    const sinceId = this.lastRenderedMessageId()
    if (sinceId == null) return

    this.replayRecentMessages(sinceId)
      .then(() => this.scrollToBottom())
      .catch((error) => {
        globalThis.console?.error?.("chat#resyncTranscript failed", error)
      })
  }

  replayRecentMessages(sinceId) {
    return this.fetchRecentMessages(sinceId)
      .then(({ messages, hasMore }) => {
        messages.forEach((message) => this.handleMessageCreated(message))

        const lastMessage = messages.at(-1)
        return hasMore && lastMessage ? this.replayRecentMessages(lastMessage.message_id) : null
      })
  }

  fetchRecentMessages(sinceId) {
    return fetch(`/chat/${this.sessionIdValue}/recent_messages?since=${encodeURIComponent(sinceId)}`, {
      headers: { Accept: "application/json" },
      credentials: "same-origin"
    })
      .then((response) => (response.ok ? response.json() : { messages: [], has_more: false }))
      .then((data) => ({ messages: data.messages || [], hasMore: data.has_more === true }))
  }

  // The highest data-message-id currently rendered — every persisted message
  // partial carries one (see app/views/chat_messages/_bubble.html.erb), and
  // ids are assigned in creation order, so the max is the resync cursor.
  lastRenderedMessageId() {
    if (!this.hasMessagesTarget) return null

    let max = null
    this.messagesTarget.querySelectorAll("[data-message-id]").forEach((element) => {
      const id = Number(element.dataset.messageId)
      if (Number.isFinite(id) && (max === null || id > max)) max = id
    })
    return max
  }

  sendMessage(event) {
    const content = event.detail.content?.trim()
    if (!content || this.streaming) return

    // Retained so a retryable rejection (handleError, data.retryable) can
    // restore the text: those rejections fire after a delivered send, once
    // chat-input#send has already cleared the composer.
    this.pendingContent = content
    this.setBusy(true)
    // ActionCable's perform returns false only when the socket is not open, so
    // the command never leaves the browser and no server error event will come
    // back to release the busy lock or restore the retry affordance. (A
    // rejected subscription keeps an open socket and returns true, so it is not
    // covered here.) Recover locally so the send stays retryable, and report
    // delivery on the event so chat-input#send keeps the typed draft when the
    // send never left the browser instead of clearing it.
    const delivered = this.subscription.perform("send_message", { content }) !== false
    event.detail.delivered = delivered
    if (delivered) {
      this.hideStarterQuestions()
    } else {
      this.recoverUndeliveredSend()
    }
  }

  // Nothing reached the server, so the user message was never persisted or
  // rendered: release the streaming lock and re-expose any onboarding starter
  // questions (no-op outside onboarding). The typed draft stays in the composer
  // because chat-input#send skips its clear on an undelivered send, and the
  // re-shown starter buttons are the retry affordance for the onboarding path,
  // so there is no composer text to restore here.
  recoverUndeliveredSend() {
    this.setBusy(false)
    this.restoreStarterQuestions()
    this.setStatus("Connection unavailable. Please try again.")
    this.showFailure("Connection unavailable. Please try again.")
  }

  // @spec ONBOARD-CHAT-017
  submitStarterQuestion(event) {
    // The button's visible label is the single source of truth for the
    // question; sendMessage trims it and guards empty content and in-flight
    // sends, so no separate data attribute or guard is needed here.
    this.sendMessage({ detail: { content: event.currentTarget.textContent } })
  }

  // @spec CHAT-API-025
  navigate(event) {
    const url = this.navigationUrl(event)
    if (!url) return

    event.preventDefault()
    this.persistPopupNavigation()
    window.dispatchEvent(new window.CustomEvent("chat:navigate", { detail: { sessionId: this.sessionIdValue } }))
    window.location.assign(url.href)
  }

  persistPopupNavigation() {
    if (!this.hasAccountIdValue) return

    const key = `paid:chat-popup:${this.accountIdValue}`
    const state = this.readPopupState(key)
    window.localStorage.setItem(key, JSON.stringify({ ...state, open: true, sessionId: this.sessionIdValue, followNavigation: true }))
  }

  readPopupState(key) {
    try {
      return JSON.parse(window.localStorage.getItem(key)) || {}
    } catch {
      return {}
    }
  }

  navigationUrl(event) {
    if (event.defaultPrevented || !this.isPrimaryNavigation(event)) return null

    const element = event.target.closest("[data-chat-navigate-url], a[href]")
    if (!element || element.target === "_blank" || element.dataset.chatToolHistoryMore != null) return null

    const href = element.dataset.chatNavigateUrl || element.getAttribute("href")
    try {
      const url = new URL(href, window.location.href)
      return url.origin === window.location.origin ? url : null
    } catch {
      return null
    }
  }

  isPrimaryNavigation(event) {
    return event.button === 0 && !event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey
  }

  submitForm(event) {
    event.target.form?.requestSubmit()
  }

  saveSettings(event) {
    const form = event.currentTarget
    const status = form.querySelector("[data-chat-settings-status]")
    if (status) status.textContent = "Saving…"
    form.requestSubmit()
  }

  settingsSubmitted(event) {
    // @spec CHAT-SESSION-PREFERENCES-002
    const status = event.currentTarget.querySelector("[data-chat-settings-status]")
    if (status) status.textContent = event.detail.success ? "Chat settings saved" : "Could not save chat settings"
  }

  submitTitleOnBlur(event) {
    const input = event.target
    if (input.name?.endsWith("[title]")) {
      input.form?.requestSubmit()
    }
  }

  // Measured document-relative, not viewport-relative: getBoundingClientRect
  // alone shrinks (and clamps to 0) whenever the page is scrolled as the
  // controller connects — a Turbo restoration visit, or a user who scrolls
  // before JS boots. That understates the offset, sizes the panel taller than
  // the viewport, and hands the scroll role back to the document, which is the
  // exact failure the bound exists to prevent. The document offset is
  // scroll-invariant, so the panel is bound the same on every visit.
  updateViewportHeight() {
    const scrollY = globalThis.window?.scrollY || 0
    const top = Math.max(this.element.getBoundingClientRect().top + scrollY, 0)
    this.element.style.setProperty("--chat-panel-offset-top", `${Math.ceil(top)}px`)
  }

  handleScroll() {
    if (!this.hasContainerTarget) return

    const threshold = 48
    const distanceFromBottom = this.containerTarget.scrollHeight - this.containerTarget.scrollTop - this.containerTarget.clientHeight
    this.autoScroll = distanceFromBottom <= threshold

    if (this.hasBackToTopTarget) {
      const show = this.containerTarget.scrollTop > 200
      this.backToTopTarget.classList.toggle("opacity-100", show)
      this.backToTopTarget.classList.toggle("pointer-events-auto", show)
      this.backToTopTarget.classList.toggle("opacity-0", !show)
      this.backToTopTarget.classList.toggle("pointer-events-none", !show)
    }

    if (this.hasStickyJumpToLatestTarget) {
      const anchor = this.lastAssistantTextResponse()
      const showJump = anchor
        // Anchor-relative: show only when the user has scrolled past the
        // start of the last response. A fixed pixel threshold would surface
        // the button even when a click would be a no-op (#4174).
        ? anchor.getBoundingClientRect().top < this.containerTarget.getBoundingClientRect().top
        // No anchor means the fallback target is the bottom of the transcript.
        // Reuse the auto-scroll threshold so the button mirrors the bottom-
        // visibility rule used elsewhere.
        : distanceFromBottom > threshold
      this.stickyJumpToLatestTarget.classList.toggle("opacity-100", showJump)
      this.stickyJumpToLatestTarget.classList.toggle("pointer-events-auto", showJump)
      this.stickyJumpToLatestTarget.classList.toggle("opacity-0", !showJump)
      this.stickyJumpToLatestTarget.classList.toggle("pointer-events-none", !showJump)
    }
  }

  handleEvent(data) {
    switch (data.type) {
    case "message_created":
      this.handleMessageCreated(data)
      break
    case "turn_status":
      this.handleTurnStatus(data)
      break
      case "diagram_created":
        this.handleDiagramCreated(data)
        break
    case "message_deleted":
      this.handleMessageDeleted(data)
      break
    case "message_tool_call":
      this.handleMessageToolCall(data)
      break
    case "message_tool_result":
      this.handleMessageToolResult(data)
      break
    case "message_tool_confirmation":
      this.handleMessageToolConfirmation(data)
      break
    case "message_tool_resolved":
      this.handleMessageToolResolved(data)
      break
    case "message_start":
      this.handleMessageStart(data)
      break
    case "message_chunk":
      this.handleMessageChunk(data)
      break
    case "message_complete":
      this.handleMessageComplete(data)
      break
    case "capability_changed":
      this.handleCapabilityChanged(data)
      break
    case "onboarding_retry":
      this.handleOnboardingRetry(data)
      break
    case "error":
      this.handleError(data)
      break
    }
  }

  handleMessageStart(data) {
    if (!data.message_id || data.message_id === this.currentStreamId) return

    this.ignoredStreamIds ||= new Set()
    this.removePendingAssistantMessage()
    this.currentStreamId = data.message_id
    this.expectedStreamSequence = 1
    this.ignoredStreamIds.delete(data.message_id)
    this.streaming = true
    this.currentAttemptToolCards = []
    this.setStatus(`Streaming ${data.model || "assistant"} response…`)
    this.showProgress("Assistant is working…")
    this.toggleTyping(true)
  }

  // @spec CHAT-API-022 @spec CHAT-API-023
  // A mid-stream disconnect clears currentStreamId (resetStreamingState), but
  // the turn is still in flight server-side — ProcessMessageJob only ever
  // broadcasts message_start once, so reconnecting resumes receiving chunks
  // for that same stream id with no new message_start to re-arm tracking.
  // ensureAssistantMessage recreates the bubble regardless of tracking state,
  // so an unowned chunk re-arms that stream. Once another stream is active,
  // however, late chunks from the disconnected stream must not take ownership
  // or a later terminal event could tear down the new stream's bubble (#4225).
  handleMessageChunk(data) {
    if (data.message_id == null) return

    if (!this.currentStreamId) {
      if (this.ignoredStreamIds.has(data.message_id)) return
      this.currentStreamId = data.message_id
      this.streaming = true
      this.dispatchChatState("chat:busy")
      this.showProgress("Assistant is working…")
    }
    if (this.ignoredStreamIds.has(data.message_id) || !this.streamEventMatches(data)) return

    const sequence = Number(data.sequence)
    if (!Number.isInteger(sequence) || sequence !== this.expectedStreamSequence) {
      this.invalidateStream(data.message_id)
      return
    }

    const message = this.ensureAssistantMessage(data.message_id)
    const controller = this.messageControllerFor(message)
    controller?.appendContent(data.content || "")
    this.expectedStreamSequence += 1
    this.scrollToBottom()
  }

  // @spec CHAT-API-022 @spec CHAT-API-023
  handleMessageComplete(data) {
    const streamId = data.message_id || this.currentStreamId
    this.removeStreamingMessage(streamId)
    this.ignoredStreamIds ||= new Set()
    this.ignoredStreamIds.delete(streamId)
    if (data.message_id && this.currentStreamId && data.message_id !== this.currentStreamId) return
    this.streaming = false
    this.currentStreamId = null
    this.pendingContent = null
    this.setBusy(false)
    this.toggleTyping(false)
    this.setStatus("Ready")
    this.incrementTokenUsage(data.tokens)
    this.scrollToBottom()
  }

  // @spec QUESTION-EXPLORATION-012
  handleDiagramCreated(data) {
    if (!data.html || !this.hasMessagesTarget) return
    if (this.messagesTarget.querySelector(`[data-chat-diagram-id="${data.diagram_id}"]`)) return

    this.removeDiagramForQuestion(data.question_key)
    this.messagesTarget.insertAdjacentHTML("beforeend", data.html)
    this.scrollToBottom()
  }

  removeDiagramForQuestion(questionKey) {
    if (typeof questionKey !== "string") return

    this.messagesTarget.querySelectorAll("[data-diagram-question-key]").forEach((diagram) => {
      if (diagram.dataset.diagramQuestionKey === questionKey) diagram.remove()
    })
  }

  // Updates the workspace-capability badge in place when the background
  // provisioner finishes (RDR-037), so the inline→container transition is
  // visible without a page reload. Conversation history is unaffected.
  handleCapabilityChanged(data) {
    const capability = data.container_capability
    if (!capability) return

    const badgeStyles = {
      none: "bg-gray-100 text-gray-600",
      pending: "bg-amber-100 text-amber-800",
      provisioning: "bg-amber-100 text-amber-800",
      ready: "bg-green-100 text-green-700",
      failed: "bg-rose-100 text-rose-700",
      stopped: "bg-gray-100 text-gray-600"
    }
    const iconStyles = {
      none: "text-gray-500 fill-current",
      pending: "text-amber-500 fill-current",
      provisioning: "text-amber-500 fill-current",
      ready: "text-green-500 fill-current",
      failed: "text-rose-500 fill-current",
      stopped: "text-gray-500 fill-current"
    }
    const badgeClasses = badgeStyles[capability] || badgeStyles.none
    const iconClasses = iconStyles[capability] || iconStyles.none

    this.capabilityBadgeTargets.forEach((badge) => {
      badge.textContent = data.container_capability_label || capability.charAt(0).toUpperCase() + capability.slice(1)
      badge.className = `inline-flex items-center rounded-full px-2 py-1 text-xs font-medium ${badgeClasses}`
      badge.dataset.capability = capability
    })

    this.capabilityPanelTargets.forEach((panel) => {
      panel.dataset.chatCapability = capability
    })

    this.capabilityLabelTargets.forEach((label) => {
      label.textContent = data.container_capability_label || capability
    })

    this.capabilityIconTargets.forEach((icon) => {
      this.setElementClassName(icon, `h-4 w-4 ${iconClasses}`)
    })

    this.updateCapabilityActions(capability)
    this.updateCapabilityRepos(data.cloned_repos || [])

    if (capability === "ready") {
      this.setStatus("Workspace ready")
    } else if (capability === "failed") {
      this.setStatus("Workspace unavailable")
    }
  }

  handleError(data) {
    const streamId = data.message_id || this.currentStreamId
    this.removeStreamingMessage(streamId)
    this.ignoredStreamIds ||= new Set()
    this.ignoredStreamIds.delete(streamId)
    if (data.message_id && this.currentStreamId && data.message_id !== this.currentStreamId) return
    this.streaming = false
    this.currentStreamId = null
    this.setBusy(false)
    this.toggleTyping(false)
    // Restore the retry affordance (onboarding starter questions and the typed
    // draft) only for rejections the server marks `retryable` — those that fire
    // before the user message is persisted, so nothing was rendered for this
    // send yet. That covers every ChatChannel#send_message guard (authorization,
    // rate limit, oversized content, and the unexpected-error rescue), none of
    // which persist, plus the pre-persist token-limit check. Error paths after
    // persist_user_message (provider fallback exhaustion, mid-loop rate limits,
    // unexpected loop failures) already rendered the user message via a
    // message_created broadcast, so they omit the flag and restoring here would
    // duplicate it.
    if (data.retryable) {
      this.restoreStarterQuestions()
      this.restorePendingContent()
    }
    this.setStatus(data.message || "An unexpected error occurred")
    this.showFailure(data.message || "Response stopped. Please send a new message.")
  }

  handleOnboardingRetry(data) {
    this.setStatus(data.message)
    if (data.redirect_url) window.location.assign(data.redirect_url)
  }

  // Puts the rejected turn's text back into the input (e.g. after a
  // token-limit rejection) so it can be copied into a new chat or retried
  // once the limit changes, instead of being silently lost. Dispatching
  // "input" re-triggers chat-input's own resize/char-count handling.
  restorePendingContent() {
    // Never clobber a draft the user has since typed into the composer.
    if (!this.pendingContent || !this.hasInputTarget || this.inputTarget.value?.trim()) return

    this.inputTarget.value = this.pendingContent
    this.inputTarget.dispatchEvent(new window.Event("input", { bubbles: true }))
    this.pendingContent = null
  }

  setBusy(busy) {
    this.streaming = busy
    this.dispatchChatState(busy ? "chat:busy" : "chat:idle")
    if (busy) {
      this.setStatus("Waiting for assistant…")
      this.showProgress("Assistant is working…")
    } else {
      this.hideProgress()
    }
  }

  hideStarterQuestions() {
    if (this.hasStarterQuestionsTarget) this.starterQuestionsTarget.classList.add("hidden")
  }

  showStarterQuestions() {
    if (this.hasStarterQuestionsTarget) this.starterQuestionsTarget.classList.remove("hidden")
  }

  // @spec ONBOARD-CHAT-017
  // Re-expose the onboarding starter questions only while this session still
  // has no rendered user turn. A failed first send is retryable through the
  // prompts, but a rejection of a later send (e.g. a pre-persist token-limit
  // check) must not resurrect them once a user message exists.
  restoreStarterQuestions() {
    if (this.userTurnRendered) return
    this.showStarterQuestions()
  }

  // @spec CHAT-TURN-RECOVERY-009
  handleTurnStatus(data) {
    if (this.streaming) return
    if (["pending", "streaming"].includes(data.status) && !data.awaiting_confirmation) {
      this.setBusy(true)
    } else if (data.status === "failed") {
      this.showFailure("Response stopped. See the notice in the transcript or send a new message.")
    } else {
      this.hideProgress()
    }
  }

  showProgress(message) {
    if (!this.hasProgressTarget) return
    this.progressTarget.classList.remove("hidden")
    this.progressTarget.classList.remove("border-rose-100", "bg-rose-50", "text-rose-800")
    this.progressTarget.classList.add("border-indigo-100", "bg-indigo-50", "text-indigo-800")
    this.progressTarget.querySelector?.("[data-chat-progress-dot]")?.classList.remove("hidden")
    if (this.hasProgressTextTarget) this.progressTextTarget.textContent = message
  }

  showFailure(message) {
    if (!this.hasProgressTarget) return
    this.progressTarget.classList.remove("hidden", "border-indigo-100", "bg-indigo-50", "text-indigo-800")
    this.progressTarget.classList.add("border-rose-100", "bg-rose-50", "text-rose-800")
    this.progressTarget.querySelector?.("[data-chat-progress-dot]")?.classList.add("hidden")
    if (this.hasProgressTextTarget) this.progressTextTarget.textContent = message
  }

  hideProgress() {
    if (this.hasProgressTarget) this.progressTarget.classList.add("hidden")
  }

  dispatchChatState(name) {
    const inputForm = this.element.querySelector("[data-controller~='chat-input']")
    inputForm?.dispatchEvent(new window.CustomEvent(name, { bubbles: true }))
  }

  setStatus(message) {
    if (this.hasStatusTarget) {
      this.statusTarget.textContent = message
    }
  }

  toggleTyping(show) {
    if (!this.hasTypingIndicatorTarget) return

    this.typingIndicatorTarget.classList.toggle("hidden", !show)
  }

  ensureAssistantMessage(streamId, model = null) {
    const existing = this.messagesTarget.querySelector(`article[data-stream-message-id="${streamId}"]`)
    if (existing) return existing

    const wrapper = document.createElement("div")
    wrapper.className = "flex justify-start"

    const article = document.createElement("article")
    article.className = "max-w-3xl px-0 py-1 text-[15px] text-gray-900"
    article.dataset.controller = "chat-message"
    article.dataset.chatMessageRoleValue = "assistant"
    article.dataset.chatMessageMarkdownValue = "true"
    article.dataset.streamMessageId = streamId

    const meta = document.createElement("div")
    meta.className = "mb-3 flex items-center gap-2"

    const modelLabel = document.createElement("span")
    modelLabel.className = "text-xs font-medium text-gray-500"
    modelLabel.textContent = model || "Assistant"

    const timestamp = document.createElement("span")
    timestamp.className = "text-xs text-gray-400"
    timestamp.textContent = "just now"

    meta.append(modelLabel, timestamp)

    const content = document.createElement("div")
    content.className = "chat-markdown"
    content.dataset.chatMessageTarget = "content"
    content.dataset.rawContent = ""

    article.append(meta, content)
    wrapper.append(article)
    this.messagesTarget.append(wrapper)
    return article
  }

  handleMessageToolCall(data) {
    if (!data.html) return

    const card = this.buildMessageElement(data.html)
    if (!card) return

    this.appendToolCard(card)
    this.setStatus(`Running ${data.tool_name || "tool"}…`)
    this.showProgress(`Running ${data.tool_name || "tool"}…`)
    this.scrollToBottom()
  }

  handleMessageToolResult(data) {
    if (!data.html) return

    const card = this.buildMessageElement(data.html)
    if (!card) return

    this.appendToolCard(card)
    this.showProgress("Tool finished. Assistant is continuing…")
    this.scrollToBottom()
  }

  // @spec CHAT-API-024
  // The first live card stays standalone because a stream cannot know whether
  // another tool event follows. A second adjacent card upgrades that pair into
  // the same quiet container used by persisted transcript rendering.
  appendToolCard(card) {
    this.appendGroupedToolCard(card)
    this.trackAttemptToolCard(card)
  }

  // @spec CHAT-API-024
  // Keep live tool-event cleanup separate from persisted rows replayed after a
  // reconnect: both use the same grouping behavior, but only live cards belong
  // to the current fallback attempt.
  appendGroupedToolCard(card) {
    const group = this.currentLiveToolGroup() || this.groupTrailingToolCard()

    if (group) {
      group.querySelector("[data-chat-tool-group-cards]").append(card)
      this.updateToolGroupSummary(group)
    } else {
      this.messagesTarget.append(card)
    }
  }

  currentLiveToolGroup() {
    const lastMessage = this.messagesTarget.lastElementChild
    return lastMessage?.matches("[data-chat-tool-group]") ? lastMessage : null
  }

  groupTrailingToolCard() {
    const trailingCard = this.messagesTarget.lastElementChild
    if (!trailingCard?.querySelector("[data-chat-tool-card]:not([data-chat-tool-pending])")) return null

    const group = this.createLiveToolGroup()
    trailingCard.replaceWith(group)
    group.querySelector("[data-chat-tool-group-cards]").append(trailingCard)
    this.updateToolGroupSummary(group)
    return group
  }

  createLiveToolGroup() {
    const group = document.createElement("details")
    group.className = "group max-w-3xl"
    group.dataset.chatToolGroup = ""
    group.innerHTML = `
      <summary class="flex cursor-pointer list-none items-center gap-2 rounded-md bg-gray-50 px-4 py-1.5 text-xs font-medium text-gray-500 marker:hidden hover:bg-gray-100">
        <svg class="h-3 w-3 transition-transform group-open:rotate-180" fill="none" viewBox="0 0 24 24" stroke-width="2" stroke="currentColor" aria-hidden="true"><path stroke-linecap="round" stroke-linejoin="round" d="m19.5 8.25-7.5 7.5-7.5-7.5" /></svg>
        <span data-chat-tool-group-summary></span>
      </summary>
      <div class="mt-2 space-y-3" data-chat-tool-group-cards></div>
    `
    return group
  }

  updateToolGroupSummary(group) {
    const count = group.querySelectorAll("[data-chat-tool-card]").length
    const summary = group.querySelector("[data-chat-tool-group-summary]")
    const shown = group.querySelector("[data-chat-tool-history-more]") ? " shown" : ""
    if (summary) summary.textContent = `${count} tool action${count === 1 ? "" : "s"}${shown}`
  }

  // @spec CHAT-API-024 CHAT-API-027
  refreshToolGroupSummary(event) {
    this.updateToolGroupSummary(event.currentTarget)
  }

  handleMessageToolConfirmation(data) {
    if (!this.streamEventMatches(data)) return

    // @spec CHAT-API-023
    // A write-tool pause can follow reasoning/narration text that already
    // streamed into the bubble but was never persisted as its own message
    // (the turn isn't done — it's paused awaiting approval), so it would
    // otherwise orphan at the transcript tail until the next turn (#4225).
    this.removePendingAssistantMessage()

    if (data.html) {
      const card = this.buildMessageElement(data.html)
      if (card) {
        this.messagesTarget.append(card)
        this.scrollToBottom()
      }
    }

    this.streaming = false
    this.currentStreamId = null
    this.pendingContent = null
    this.setBusy(false)
    this.toggleTyping(false)
    this.setStatus(`Waiting for approval to run ${data.tool_name || "tool"}…`)
  }

  streamEventMatches(data) {
    return this.currentStreamId === (data.stream_message_id || data.message_id)
  }

  handleMessageToolResolved(data) {
    if (!data.html) return

    const card = this.buildMessageElement(data.html)
    if (!card) return

    const existing = this.messageElementById(data.message_id)
    if (existing) {
      this.renderedMessageElement(existing)?.replaceWith(card)
      this.mergeResolvedCardIntoAdjacentRun(card)
    } else {
      this.messagesTarget.append(card)
    }
    this.scrollToBottom()
  }

  // @spec CHAT-API-024
  // A pending confirmation stands alone while it waits for the user. Once the
  // user resolves it, the card is no longer pending, so it should merge into
  // the preceding tool run instead of sitting between that run and the next
  // tool card — otherwise the next tool result groups only with the resolved
  // card, leaving two disclosures for what is logically one run, while a
  // reload renders the same maximal run as one disclosure. The replaceWith
  // above always places the card at the position of the old pending card,
  // which is a direct child of messagesTarget (a pending confirmation cannot
  // already be inside a group), so we only merge when that placement holds —
  // otherwise a duplicate resolve would nest a fresh group inside the group
  // the original merge already created.
  mergeResolvedCardIntoAdjacentRun(card) {
    if (card.parentElement !== this.messagesTarget) return
    if (!this.groupableToolCard(card)) return

    const precedingGroup = card.previousElementSibling?.matches?.("[data-chat-tool-group]") ? card.previousElementSibling : null
    if (precedingGroup) {
      card.remove()
      precedingGroup.querySelector("[data-chat-tool-group-cards]").append(card)
      this.updateToolGroupSummary(precedingGroup)
      return
    }

    const precedingCard = card.previousElementSibling
    if (precedingCard?.querySelector?.("[data-chat-tool-card]:not([data-chat-tool-pending])")) {
      const group = this.createLiveToolGroup()
      card.remove()
      precedingCard.replaceWith(group)
      group.querySelector("[data-chat-tool-group-cards]").append(precedingCard)
      group.querySelector("[data-chat-tool-group-cards]").append(card)
      this.updateToolGroupSummary(group)
    }
  }

  approveToolCall(event) {
    this.resolveToolCall(event, "approve")
  }

  denyToolCall(event) {
    this.resolveToolCall(event, "deny")
  }

  resolveToolCall(event, decision) {
    const messageId = this.messageIdFor(event.target)
    if (!messageId) return

    this.setBusy(true)
    this.setStatus("Resolving confirmation…")
    this.subscription.perform("resolve_tool_call", { message_id: messageId, decision })
  }

  // @spec CHAT-TURN-RECOVERY-005
  resumeStalledTurn(event) {
    const chatTurnId = event.target.closest("[data-chat-turn-id]")?.dataset.chatTurnId
    if (!chatTurnId) return

    event.target.disabled = true
    this.setBusy(true)
    this.setStatus("Resuming…")
    this.subscription.perform("recover_stalled_turn", { chat_turn_id: chatTurnId })
  }

  handleMessageCreated(data) {
    if (!data.html) return

    // Once this session has a rendered user turn, the onboarding starter
    // questions must stay hidden for the rest of the page view — restoring
    // them would contradict ONBOARD-CHAT-017 and, on a post-persist rejection,
    // invite a duplicate send (@spec ONBOARD-CHAT-017).
    if (data.role === "user") this.userTurnRendered = true

    if (data.fallback_notice) {
      this.removeCurrentAttemptArtifacts()
    }

    const messageElement = this.buildMessageElement(data.html)
    if (!messageElement) return
    if (messageElement.matches?.("[data-chat-turn-failure-notice]")) this.hideProgress()

    if (data.message_id) {
      const existingMessage = this.messageElementById(data.message_id)
      if (existingMessage) {
        this.renderedMessageElement(existingMessage)?.replaceWith(messageElement)
        this.scrollToBottom()
        return
      }
    }

    if (data.stream_message_id) {
      const existingMessage = this.messagesTarget.querySelector(`article[data-stream-message-id="${data.stream_message_id}"]`)
      if (existingMessage) {
        this.renderedMessageElement(existingMessage)?.replaceWith(messageElement)
        this.scrollToBottom()
        return
      }
    }

    this.removeLiveDiagramDuplicates(messageElement)
    this.appendCreatedMessage(messageElement)
    this.scrollToBottom()
  }

  // @spec QUESTION-EXPLORATION-003 QUESTION-EXPLORATION-012
  // Diagram creation is broadcast before the tool-result message is persisted.
  // Retain a diagram in newly replayed markup unless its live counterpart is
  // already in the transcript; this preserves reload and reconnect rendering.
  removeLiveDiagramDuplicates(messageElement) {
    const existingDiagramIds = new Set(
      Array.from(
        this.messagesTarget.querySelectorAll?.("[data-chat-diagram-id]") || [],
        (diagram) => diagram.dataset.chatDiagramId
      )
    )
    messageElement.querySelectorAll?.("[data-chat-diagram-id]").forEach((diagram) => {
      if (existingDiagramIds.has(diagram.dataset.chatDiagramId)) diagram.remove()
    })
  }

  // @spec CHAT-API-024
  // A reconnect replays persisted rows through handleMessageCreated. Preserve
  // consecutive non-pending tool rows as one group without tracking them as
  // discardable cards from the current live attempt.
  appendCreatedMessage(messageElement) {
    if (this.groupableToolCard(messageElement)) {
      this.appendGroupedToolCard(messageElement)
    } else {
      this.messagesTarget.append(messageElement)
    }
  }

  groupableToolCard(messageElement) {
    const selector = "[data-chat-tool-card]:not([data-chat-tool-pending])"
    return messageElement.matches?.(selector) || messageElement.querySelector(selector)
  }

  handleMessageDeleted(data) {
    if (!data.message_id) return

    const messageElement = this.messageElementById(data.message_id)
    this.renderedMessageElement(messageElement)?.remove()
  }

  buildMessageElement(html) {
    const template = document.createElement("template")
    template.innerHTML = html.trim()
    return template.content.firstElementChild
  }

  // @spec CHAT-API-022 @spec CHAT-API-023
  // Unconditional by design: every terminal path that calls this (message
  // completion, tool-confirmation pause, provider error, reconnect) either
  // already replaced the bubble with a persisted message_created — in which
  // case the data-stream-message-id selector below finds nothing and this is
  // a no-op — or the turn ended with no replacement, in which case the
  // streamed text was never persisted and must not linger as a frozen
  // partial at the transcript tail (#4225). Preserving content here is
  // exactly backwards: it only preserves text in the one case it is stale.
  removePendingAssistantMessage() {
    this.removeStreamingMessage(this.currentStreamId)
  }

  removeStreamingMessage(streamId) {
    if (!streamId) return

    const pendingMessage = this.messagesTarget.querySelector(`article[data-stream-message-id="${streamId}"]`)
    pendingMessage?.closest("div")?.remove()
  }

  invalidateStream(streamId) {
    this.ignoredStreamIds.add(streamId)
    this.removeStreamingMessage(streamId)
    this.setStatus("Waiting for saved response…")
  }

  // On a runner fallback the partial answer AND any tool_call / tool_result
  // cards the failed attempt already rendered are stale: the backend discards
  // the matching rows (FallbackLoop#discard_partial_attempt) and the fallback
  // runner produces a fresh turn. The in-flight assistant bubble is removed and
  // the tool cards this attempt appended (tracked in currentAttemptToolCards)
  // are torn down, so the UI never lingers on tool activity that no longer
  // exists. The stream ID stays active: fallback chunks share its contiguous
  // sequence and render into a fresh bubble after the stale one is removed.
  removeCurrentAttemptArtifacts() {
    this.removeCurrentAssistantMessage()
    this.removeCurrentAttemptToolCards()
  }

  // Tool cards appended during the in-flight attempt. Reset on each
  // message_start so a prior turn's cards are never touched, and cleared again
  // here after a fallback so the fallback attempt's cards (if any) start fresh.
  trackAttemptToolCard(card) {
    this.currentAttemptToolCards ||= []
    this.currentAttemptToolCards.push(card)
  }

  removeCurrentAttemptToolCards() {
    (this.currentAttemptToolCards || []).forEach((card) => this.removeToolCard(card))
    this.currentAttemptToolCards = []
  }

  // @spec CHAT-API-024
  // Fallback cleanup tracks individual cards, but a live grouping wrapper is
  // only presentation chrome and must leave with its final tracked card.
  removeToolCard(card) {
    const group = card.closest?.("[data-chat-tool-group]")
    card.remove()
    if (group) {
      if (!group.querySelector("[data-chat-tool-card]")) group.remove()
      else this.updateToolGroupSummary(group)
    }
  }

  // On a runner fallback the partial answer from the failed runner is discarded
  // unconditionally: the fallback runner produces a fresh answer, so any
  // partial text from the failed attempt is stale. Keeping currentStreamId
  // lets the fallback attempt continue streaming into a fresh bubble.
  removeCurrentAssistantMessage() {
    if (!this.currentStreamId) return

    const pendingMessage = this.messagesTarget.querySelector(`article[data-stream-message-id="${this.currentStreamId}"]`)
    pendingMessage?.closest("div")?.remove()
  }

  messageElementById(messageId) {
    return this.messagesTarget.querySelector(`[data-message-id="${messageId}"]`)
  }

  renderedMessageElement(element) {
    return element?.closest("details, div.flex.justify-start, div.justify-end, div.justify-center")
  }

  messageIdFor(element) {
    const container = element.closest("[data-message-id]")
    return container?.dataset.messageId
  }

  messageControllerFor(element) {
    return this.application.getControllerForElementAndIdentifier(element, "chat-message")
  }

  updateCapabilityActions(capability) {
    this.toggleCapabilityActions("[data-chat-capability-ready-only]", capability === "ready")
    this.toggleCapabilityActions("[data-chat-capability-stopped-only]", capability === "stopped")
  }

  // Revealing an action inside a closed disclosure chain reveals nothing, so
  // unfold Workspace and its Session details parent with it. Without this a
  // workspace that stops mid-session hides its own recovery button.
  // Only unfold on an actual hidden -> shown transition — same-state snapshot
  // broadcasts (e.g. a clone_manifest rebroadcast that still carries
  // container_capability: "ready") would otherwise force a disclosure the user
  // just collapsed back open.
  toggleCapabilityActions(selector, show) {
    this.element.querySelectorAll(selector).forEach((element) => {
      const wasHidden = element.classList.contains("hidden")
      element.classList.toggle("hidden", !show)
      if (show && wasHidden) this.openDisclosureChain(element.closest("[data-chat-workspace-disclosure]"))
    })
  }

  openDisclosureChain(disclosure) {
    let current = disclosure

    while (current) {
      current.setAttribute("open", "")
      current = current.parentElement?.closest("details")
    }
  }

  updateCapabilityRepos(repos) {
    this.capabilityReposTargets.forEach((container) => {
      if (repos.length === 0) {
        container.innerHTML = "<p class=\"rounded-md bg-white px-3 py-2 text-sm text-gray-500 ring-1 ring-gray-200\">No repos cloned yet.</p>"
        return
      }

      container.innerHTML = repos.map((repo) => {
        const staleBadge = repo.stale ? "<span class=\"inline-flex items-center rounded-full bg-rose-100 px-2 py-0.5 text-[11px] font-medium text-rose-700\">stale</span>" : ""
        const staleReason = repo.stale_reason ? `<p class="mt-1 text-xs text-rose-600">${this.escapeHtml(repo.stale_reason)}</p>` : ""

        return `<div class="rounded-md bg-white px-3 py-2 text-sm text-gray-700 ring-1 ring-gray-200">
          <div class="flex items-center justify-between gap-2">
            <p class="font-medium text-gray-900">${this.escapeHtml(repo.project_full_name || repo.project_name || `Project #${repo.project_id}`)}</p>
            ${staleBadge}
          </div>
          <p class="mt-1 font-mono text-xs text-gray-500">${this.escapeHtml(repo.path || "")}</p>
          <p class="mt-1 text-xs text-gray-500">Clone identity: ${this.escapeHtml(repo.token_identity || "unknown")}</p>
          ${staleReason}
        </div>`
      }).join("")
    })
  }

  escapeHtml(value) {
    return String(value)
      .replaceAll("&", "&amp;")
      .replaceAll("<", "&lt;")
      .replaceAll(">", "&gt;")
      .replaceAll("\"", "&quot;")
      .replaceAll("'", "&#39;")
  }

  setElementClassName(element, className) {
    if (typeof element.setAttribute === "function") {
      element.setAttribute("class", className)
      return
    }

    element.className = className
  }

  incrementTokenUsage(tokens) {
    if (!tokens) return

    const delta = (Number(tokens.input) || 0) + (Number(tokens.output) || 0)
    if (!delta) return

    this.tokenUsageTargets.forEach((target) => {
      const current = Number(target.textContent.replace(/[^0-9]/g, "")) || 0
      target.textContent = (current + delta).toLocaleString()
    })
  }

  scrollToBottom() {
    if (!this.hasContainerTarget) return
    if (!this.autoScroll) return

    const streamController = this.application.getControllerForElementAndIdentifier(this.containerTarget, "chat-stream")
    if (streamController) {
      streamController.scrollToBottom()
    } else {
      this.containerTarget.scrollTop = this.containerTarget.scrollHeight
    }
  }

  scrollToTop() {
    this.smoothScrollTo(0)
  }

  scrollToInput() {
    if (!this.hasContainerTarget) return
    this.smoothScrollTo(this.containerTarget.scrollHeight)
  }

  // @spec CHAT-SCROLL-001 — Jump to the top of the last assistant text
  // response (smoothly). Falls back to the bottom of the container when the
  // chat has no assistant text message yet — a new chat, or one whose last
  // turn is a user message — so the click still does something useful.
  scrollToLatestResponse() {
    if (!this.hasContainerTarget) return
    this.smoothScrollTo(this.latestResponseScrollTop())
  }

  // @spec CHAT-SCROLL-001 — On a forward navigation into the chat, jump
  // instantly (no animation) to the same anchor the sticky button would
  // target, so users land on the latest assistant answer without having to
  // scroll. Turbo restores the document scroll position but not this overflow
  // container, so restoration visits recover the saved transcript position
  // when it is available and otherwise use the forward-visit target.
  jumpToLatestResponseOnLoad() {
    if (!this.hasContainerTarget) return
    if (this.isTurboRestorationVisit() && this.restoreTranscriptScrollPosition()) {
      this.handleScroll()
      return
    }

    const target = this.latestResponseScrollTop()
    if (target == null) return
    this.containerTarget.scrollTop = target
    this.handleScroll()
  }

  latestResponseScrollTop() {
    if (!this.hasContainerTarget) return null

    const anchor = this.lastAssistantTextResponse()
    if (anchor) return this.anchorScrollTopWithinContainer(anchor)

    return this.containerTarget.scrollHeight
  }

  // @spec CHAT-SCROLL-001 @spec CHAT-API-023
  // The last persisted assistant text message inside the transcript — tool
  // calls render without that flag and are skipped. Streaming bubbles from
  // ensureAssistantMessage carry data-stream-message-id and are explicitly
  // excluded: they are not yet persisted (and may never be, if the turn ends
  // in an error or reconnect), so anchoring "Jump to latest" on one would
  // land on text that can vanish or get rewritten under the user (#4225).
  // While a turn is actively streaming this falls back to the previous
  // persisted response, or null if there isn't one yet.
  lastAssistantTextResponse() {
    if (!this.hasMessagesTarget) return null
    const articles = this.messagesTarget.querySelectorAll(
      'article[data-message-id][data-chat-message-role-value="assistant"][data-chat-message-markdown-value="true"]'
    )
    return articles[articles.length - 1] || null
  }

  // Container-relative scrollTop of an anchor inside `messagesTarget`.
  // offsetTop would be cheaper but is unreliable: the messages wrapper can
  // nest flex/justify items (system-prompt disclosure, tool-call cards,
  // streaming bubbles), so the anchor's offsetTop is measured against the
  // nearest positioned ancestor, not the scroll container. Walking the rect
  // gives the real container-relative offset (#4174).
  anchorScrollTopWithinContainer(anchor) {
    if (!this.hasContainerTarget) return null
    const containerRect = this.containerTarget.getBoundingClientRect()
    const anchorRect = anchor.getBoundingClientRect()
    return this.containerTarget.scrollTop + (anchorRect.top - containerRect.top)
  }

  // True when the page was re-entered through browser history (back/forward)
  // or a Turbo restoration visit. Native browser restoration preserves an
  // element's position; Turbo restoration instead uses the saved position.
  isTurboRestorationVisit() {
    const visit = globalThis.Turbo?.navigator?.currentVisit
    if (visit) return visit.action === "restore"

    const navEntry = globalThis.performance?.getEntriesByType?.("navigation")?.[0]
    return navEntry?.type === "back_forward"
  }

  // Turbo snapshots restore the document's scroll position but reset this
  // overflow container to its initial position. Keep the position scoped to
  // the chat session so Back/Forward returns readers to the same response.
  rememberTranscriptScrollPosition() {
    if (!this.hasContainerTarget) return

    try {
      globalThis.sessionStorage?.setItem(this.transcriptScrollStorageKey(), String(this.containerTarget.scrollTop))
    } catch {
      // sessionStorage is unavailable in some private-browsing contexts.
    }
  }

  restoreTranscriptScrollPosition() {
    try {
      const saved = globalThis.sessionStorage?.getItem(this.transcriptScrollStorageKey())
      if (saved == null || saved.trim() === "") return false

      const position = Number(saved)
      if (!Number.isFinite(position) || position < 0) return false

      this.containerTarget.scrollTop = position
      return true
    } catch {
      return false
    }
  }

  transcriptScrollStorageKey() {
    return `paid:chat-scroll:${this.sessionIdValue}`
  }

  // Element.scrollTo({ behavior: "smooth" }) is unreliable on iOS Safari,
  // especially in PWA / standalone mode — the call silently does nothing.
  // A requestAnimationFrame loop that sets scrollTop directly works on every
  // browser because scrollTop assignment is universally supported.
  smoothScrollTo(target) {
    if (!this.hasContainerTarget) return
    if (this.scrollAnimationId) cancelAnimationFrame(this.scrollAnimationId)

    const container = this.containerTarget
    if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) {
      container.scrollTop = target
      return
    }

    const start = container.scrollTop
    const distance = target - start
    if (distance === 0) return

    const duration = 300
    const startTime = performance.now()

    const step = (now) => {
      const progress = Math.min((now - startTime) / duration, 1)
      const eased = progress < 0.5 ? 2 * progress * progress : 1 - (-2 * progress + 2) ** 2 / 2
      container.scrollTop = start + distance * eased
      if (progress < 1) {
        this.scrollAnimationId = requestAnimationFrame(step)
      } else {
        this.scrollAnimationId = null
      }
    }

    this.scrollAnimationId = requestAnimationFrame(step)
  }
}
