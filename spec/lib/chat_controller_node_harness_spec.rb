# frozen_string_literal: true

require "open3"
require "rails_helper"

class ChatControllerNodeHarness
  SCRIPT = <<~JAVASCRIPT
    const fs = require("node:fs");

    const source = fs.readFileSync("app/javascript/controllers/chat_controller.js", "utf8");
    const transformed = source
      .replace('import { Controller } from "@hotwired/stimulus"', "class Controller {}")
      .replace('import consumer from "../channels/consumer"', 'const consumer = { subscriptions: { create: () => ({ perform() {}, unsubscribe() {} }) } }')
      .replace("export default class extends Controller {", "return class ChatController extends Controller {");

    const ChatController = new Function(transformed)();

    function makeController(overrides = {}) {
      const appended = [];
      const statusMessages = [];
      const controller = Object.create(ChatController.prototype);

      controller.element = { querySelector: () => null };

      controller.messagesTarget = {
        querySelector: (sel) => null,
        querySelectorAll: (sel) => [],
        append: (el) => appended.push(el)
      };
      controller.hasStatusTarget = true;
      controller.statusTarget = {
        get textContent() { return statusMessages[statusMessages.length - 1] || ""; },
        set textContent(v) { statusMessages.push(v); }
      };
      controller.hasTypingIndicatorTarget = false;
      controller.hasTokenUsageTarget = false;
      controller.autoScroll = false;
      controller.streaming = true;
      controller.currentStreamId = "test-id";
      controller.application = { getControllerForElementAndIdentifier: () => null };

      // Mock buildMessageElement to avoid needing a real DOM
      controller.buildMessageElement = (html) => html ? { outerHTML: html } : null;

      Object.assign(controller, overrides);

      // Stimulus sets hasContainerTarget to true when the container element
      // exists in the DOM. Mirror that so the defensive guards in handleScroll,
      // scrollToBottom, scrollToInput, and smoothScrollTo exercise their real
      // path whenever a containerTarget is provided.
      if ("containerTarget" in controller) {
        controller.hasContainerTarget = true;
      }

      // Same for messagesTarget — lastAssistantTextResponse guards on
      // hasMessagesTarget before walking the transcript, and the jump-to-
      // latest tests need that guard lifted to exercise the anchor path.
      if ("messagesTarget" in controller) {
        controller.hasMessagesTarget = true;
      }

      return { controller, appended, statusMessages };
    }

    // --- Smooth-scroll test helpers --------------------------------------
    // smoothScrollTo relies on requestAnimationFrame + performance.now(),
    // neither of which exists in plain Node. The mock advances a virtual
    // clock by ~16 ms per frame so the 300 ms animation completes in a single
    // synchronous pass.
    function withMockedTimers(callback) {
      let time = 1000;
      const origPerf = globalThis.performance;
      const origRAF = globalThis.requestAnimationFrame;
      const origCAF = globalThis.cancelAnimationFrame;

      globalThis.performance = { now: () => time };
      globalThis.requestAnimationFrame = (cb) => { time += 16; cb(time); return 1; };
      globalThis.cancelAnimationFrame = () => {};

      try {
        callback();
      } finally {
        globalThis.performance = origPerf;
        globalThis.requestAnimationFrame = origRAF;
        globalThis.cancelAnimationFrame = origCAF;
      }
    }

    // smoothScrollTo checks window.matchMedia("(prefers-reduced-motion: reduce)")
    // to honor the user's OS-level motion preference. Node has no `window`, so
    // stub it; defaults to "no preference reduced" unless overridden.
    function withMatchMedia(matches, callback) {
      const origWindow = globalThis.window;
      globalThis.window = { matchMedia: () => ({ matches }) };

      try {
        callback();
      } finally {
        globalThis.window = origWindow;
      }
    }

    // updateViewportHeight reads window.scrollY so the measured panel offset is
    // document-relative (scroll-invariant). Node has no `window`; stub it.
    function withScrollY(scrollY, callback) {
      const origWindow = globalThis.window;
      globalThis.window = { scrollY };

      try {
        callback();
      } finally {
        globalThis.window = origWindow;
      }
    }

    // restorePendingContent dispatches a plain window.Event. Node has no
    // `window`; stub a minimal Event constructor.
    function withWindowEvent(callback) {
      const origWindow = globalThis.window;
      globalThis.window = {
        Event: class {
          constructor(type, options = {}) {
            this.type = type;
            this.bubbles = Boolean(options.bubbles);
          }
        }
      };

      try {
        callback();
      } finally {
        globalThis.window = origWindow;
      }
    }

    function testToolCallAppendsCardAndUpdatesStatus() {
      const { controller, appended, statusMessages } = makeController();

      controller.handleMessageToolCall({ html: "<div>tool-call</div>", tool_name: "list_projects" });

      if (appended.length !== 1) {
        throw new Error(`Expected 1 appended element for tool call, got ${appended.length}`);
      }

      const lastStatus = statusMessages[statusMessages.length - 1];
      if (!lastStatus || !lastStatus.includes("list_projects")) {
        throw new Error(`Expected status to mention tool name 'list_projects', got: ${lastStatus}`);
      }

      if (!controller.streaming) {
        throw new Error("Expected streaming to remain true after tool call");
      }
    }

    // @spec CHAT-TURN-RECOVERY-009
    function testProgressRemainsVisibleThroughToolResultsAndClearsOnFailure() {
      const classes = new Set(["hidden"]);
      const progress = { classList: {
        add: (...names) => names.forEach((name) => classes.add(name)),
        remove: (...names) => names.forEach((name) => classes.delete(name))
      } };
      const progressText = { textContent: "" };
      const { controller } = makeController({
        element: { querySelector: () => null },
        hasProgressTarget: true, progressTarget: progress,
        hasProgressTextTarget: true, progressTextTarget: progressText
      });

      controller.handleMessageToolCall({ html: "<div>call</div>", tool_name: "search_code" });
      if (classes.has("hidden") || !progressText.textContent.includes("search_code")) {
        throw new Error("Tool call should show named progress");
      }
      controller.handleMessageToolResult({ html: "<div>result</div>" });
      if (classes.has("hidden") || !progressText.textContent.includes("continuing")) {
        throw new Error("Tool result should continue showing assistant progress");
      }
      controller.handleError({ message_id: "test-id", message: "failed" });
      if (classes.has("hidden") || !classes.has("bg-rose-50") || progressText.textContent !== "failed") {
        throw new Error("Failed turn should show a visible error beside the composer");
      }
    }

    function testSubscriptionRestoresActiveTurnProgress() {
      const classes = new Set(["hidden"]);
      const { controller } = makeController({
        streaming: false,
        element: { querySelector: () => null },
        hasProgressTarget: true,
        progressTarget: { classList: {
          add: (...names) => names.forEach((name) => classes.add(name)),
          remove: (...names) => names.forEach((name) => classes.delete(name))
        } },
        hasProgressTextTarget: true,
        progressTextTarget: { textContent: "" }
      });

      controller.handleTurnStatus({ status: "streaming", awaiting_confirmation: false });
      if (classes.has("hidden") || !controller.streaming) throw new Error("Active turn should restore progress and busy state");
      controller.streaming = false;
      controller.handleTurnStatus({ status: "failed", awaiting_confirmation: false });
      if (classes.has("hidden") || !classes.has("bg-rose-50")) {
        throw new Error("Reloaded failed turn should show a visible error");
      }
    }

    function testToolCallWithUnknownToolName() {
      const { controller, statusMessages } = makeController();

      controller.handleMessageToolCall({ html: "<div>tool-call</div>" });

      const lastStatus = statusMessages[statusMessages.length - 1];
      if (!lastStatus || !lastStatus.includes("tool")) {
        throw new Error(`Expected status to mention 'tool' for missing tool name, got: ${lastStatus}`);
      }
    }

    function testToolCallWithMissingHtmlDoesNotAppend() {
      const { controller, appended } = makeController();

      controller.handleMessageToolCall({ tool_name: "some_tool" });

      if (appended.length !== 0) {
        throw new Error(`Expected no appended elements when html is missing, got ${appended.length}`);
      }
    }

    function testToolResultAppendsCard() {
      const { controller, appended } = makeController();

      controller.handleMessageToolResult({ html: "<div>tool-result</div>" });

      if (appended.length !== 1) {
        throw new Error(`Expected 1 appended element for tool result, got ${appended.length}`);
      }

      if (!controller.streaming) {
        throw new Error("Expected streaming to remain true after tool result");
      }
    }

    function testToolResultWithMissingHtmlDoesNotAppend() {
      const { controller, appended } = makeController();

      controller.handleMessageToolResult({});

      if (appended.length !== 0) {
        throw new Error(`Expected no appended elements when html is missing, got ${appended.length}`);
      }
    }

    // @spec CHAT-API-024 — A live stream only learns that a run has two tool
    // cards when the second event arrives, so it upgrades the trailing card
    // into the same collapsed chrome as a persisted run.
    function testConsecutiveLiveToolCardsShareCollapsedGroupAndFallbackRemovesIt() {
      const cards = [];
      let trailing = null;
      let groupRemoved = false;
      const summary = { textContent: "" };
      const cardContainer = {
        append(card) {
          cards.push(card);
          card.closest = (selector) => selector === "[data-chat-tool-group]" ? group : null;
        }
      };
      const group = {
        querySelector(selector) {
          if (selector === "[data-chat-tool-group-cards]") return cardContainer;
          if (selector === "[data-chat-tool-group-summary]") return summary;
          if (selector === "[data-chat-tool-card]") return cards[0] || null;
          return null;
        },
        querySelectorAll(selector) {
          return selector === "[data-chat-tool-card]" ? cards : [];
        },
        remove() { groupRemoved = true; }
      };
      const messagesTarget = {
        get lastElementChild() { return trailing; },
        append(card) { trailing = card; }
      };
      const first = {
        matches: () => false,
        querySelector: (selector) => selector === "[data-chat-tool-card]:not([data-chat-tool-pending])" ? {} : null,
        replaceWith(replacement) { trailing = replacement; },
        remove() { cards.splice(cards.indexOf(first), 1); }
      };
      const second = {
        remove() { cards.splice(cards.indexOf(second), 1); }
      };
      let nextCard = first;
      const { controller } = makeController({
        messagesTarget,
        buildMessageElement: () => nextCard,
        createLiveToolGroup: () => group,
        scrollToBottom: () => {}
      });

      controller.handleMessageToolCall({ html: "first", tool_name: "search" });
      nextCard = second;
      controller.handleMessageToolResult({ html: "second" });

      if (trailing !== group || cards.length !== 2 || summary.textContent !== "2 tool actions") {
        throw new Error("Expected consecutive live tool cards to move into one collapsed group");
      }

      controller.removeCurrentAttemptToolCards();

      if (!groupRemoved || cards.length !== 0) {
        throw new Error("Expected fallback cleanup to remove an empty live tool group");
      }
    }

// @spec CHAT-API-024 — Reconnect recovery replays persisted rows through
    // handleMessageCreated, which must group tool cards without treating them
    // as stale cards belonging to the current live attempt.
    function testReplayedToolCardsUseTheGroupingPath() {
      const cards = [];
      let trailing = null;
      const summary = { textContent: "" };
      const cardContainer = {
        append(card) { cards.push(card); }
      };
      const group = {
        matches: (selector) => selector === "[data-chat-tool-group]",
        querySelector(selector) {
          if (selector === "[data-chat-tool-group-cards]") return cardContainer;
          if (selector === "[data-chat-tool-group-summary]") return summary;
          return null;
        },
        querySelectorAll: () => cards
      };
      const first = {
        matches: () => false,
        querySelector: () => ({}),
        replaceWith(replacement) { trailing = replacement; }
      };
      const second = { querySelector: () => ({}) };
      let nextCard = first;
      const { controller } = makeController({
        messagesTarget: {
          get lastElementChild() { return trailing; },
          append(card) { trailing = card; },
          querySelector: () => null
        },
        buildMessageElement: () => nextCard,
        createLiveToolGroup: () => group,
        scrollToBottom: () => {}
      });

      controller.handleMessageCreated({ html: "first", message_id: "1" });
      nextCard = second;
      controller.handleMessageCreated({ html: "second", message_id: "2" });

      if (trailing !== group || cards.length !== 2 || summary.textContent !== "2 tool actions") {
        throw new Error("Expected replayed tool cards to share one collapsed group");
      }
      if (controller.currentAttemptToolCards) {
        throw new Error("Expected replayed tool cards to stay out of the live fallback attempt");
      }
    }

    // @spec CHAT-API-024 — A pending confirmation that follows an existing
    // tool run must merge into that run when the user resolves it; otherwise
    // the next tool result groups only with the resolved card and renders two
    // disclosures for what is logically one run while a reload renders one.
    function testResolvedToolCardMergesIntoPrecedingGroup() {
      const groupChildren = [];
      const summary = { textContent: "" };
      const groupCardContainer = {
        _children: groupChildren,
        append(card) {
          card.remove();
          groupChildren.push(card);
          card._parent = groupCardContainer;
        }
      };
      const existingGroup = {
        matches: (selector) => selector === "[data-chat-tool-group]",
        querySelector(selector) {
          if (selector === "[data-chat-tool-group-cards]") return groupCardContainer;
          if (selector === "[data-chat-tool-group-summary]") return summary;
          return null;
        },
        querySelectorAll(selector) {
          if (selector === "[data-chat-tool-card]") return groupChildren;
          return [];
        }
      };
      const messagesChildren = [ existingGroup ];
      const messagesTarget = {
        _children: messagesChildren,
        get lastElementChild() { return messagesChildren[messagesChildren.length - 1] || null; },
        append(card) {
          card.remove();
          messagesChildren.push(card);
          card._parent = messagesTarget;
        },
        querySelector: () => null
      };
      function makeCard({ pending = false } = {}) {
        const card = {
          matches(selector) {
            if (selector === "[data-chat-tool-card]:not([data-chat-tool-pending])") return !pending;
            if (selector === "[data-chat-tool-pending]") return pending;
            return false;
          },
          querySelector(selector) {
            if (selector === "[data-chat-tool-card]:not([data-chat-tool-pending])") return pending ? null : card;
            return null;
          },
          // Simulate the wrapper div that contains the article. renderedMessageElement
          // walks up via closest("details, div.flex.justify-start, ..."); in the mock
          // the wrapper is the card itself, so closest returns the card.
          closest(selector) {
            if (selector.includes("div.flex.justify-start") || selector.includes("details")) return card;
            return null;
          },
          remove() {
            if (card._parent && card._parent._children) {
              const children = card._parent._children;
              const i = children.indexOf(card);
              if (i >= 0) {
                children.splice(i, 1);
                card._parent = null;
              }
            }
          },
          replaceWith(replacement) {
            if (card._parent && card._parent._children) {
              const children = card._parent._children;
              const i = children.indexOf(card);
              if (i >= 0) {
                children[i] = replacement;
                replacement._parent = card._parent;
              }
            }
          },
          get previousElementSibling() {
            if (!card._parent || !card._parent._children) return null;
            const children = card._parent._children;
            const i = children.indexOf(card);
            return i > 0 ? children[i - 1] : null;
          },
          get parentElement() {
            return card._parent || null;
          }
        };
        return card;
      }
      const callCard = makeCard();
      const resultCard = makeCard();
      const pendingCard = makeCard({ pending: true });
      const resolvedCard = makeCard();
      const nextResultCard = makeCard();
      const created = [];
      const nextForToolCall = (html) => {
        if (html === "call") return callCard;
        if (html === "result") return resultCard;
        if (html === "pending") return pendingCard;
        if (html === "resolved") return resolvedCard;
        if (html === "next-result") return nextResultCard;
        return null;
      };
      const { controller } = makeController({
        messagesTarget,
        buildMessageElement: (html) => nextForToolCall(html),
        createLiveToolGroup: () => {
          created.push(existingGroup);
          return existingGroup;
        },
        scrollToBottom: () => {},
        streamEventMatches: () => true,
        messageElementById: () => pendingCard,
        element: { querySelector: () => null },
        toggleTyping: () => {},
        dispatchChatState: () => {}
      });

      // Pre-populate: a tool call and its result already form a group.
      controller.handleMessageToolCall({ html: "call", tool_name: "search" });
      controller.handleMessageToolResult({ html: "result" });

      if (groupChildren.length !== 2 || summary.textContent !== "2 tool actions") {
        throw new Error("Expected the existing tool run to start with 2 grouped cards");
      }

      // A pending confirmation card stands alone while it waits for the user.
      controller.handleMessageToolConfirmation({ html: "pending", tool_name: "write_tool" });

      if (messagesChildren.length !== 2 || messagesChildren[1] !== pendingCard) {
        throw new Error("Expected the pending card to sit standalone after the existing group");
      }
      if (groupChildren.length !== 2) {
        throw new Error("Expected the pending card not to merge into the group yet");
      }

      // Resolve merges the now non-pending card into the preceding group.
      controller.handleMessageToolResolved({ html: "resolved", message_id: "pending-1" });

      if (messagesChildren.length !== 1 || messagesChildren[0] !== existingGroup) {
        throw new Error("Expected the resolved card to leave the trailing slot and merge into the preceding group");
      }
      if (groupChildren.length !== 3 || summary.textContent !== "3 tool actions") {
        throw new Error(`Expected the resolved card to extend the preceding group (3 cards), got ${groupChildren.length} cards and summary '${summary.textContent}'`);
      }

      // The next tool result must extend the same maximal disclosure; without
      // the merge fix it would create a separate group with just the resolved
      // card and this result.
      controller.handleMessageToolResult({ html: "next-result" });

      if (groupChildren.length !== 4 || summary.textContent !== "4 tool actions") {
        throw new Error(`Expected the next tool result to extend the merged group (4 cards), got ${groupChildren.length} cards`);
      }
      if (messagesChildren.length !== 1 || messagesChildren[0] !== existingGroup) {
        throw new Error("Expected the next tool result to land inside the merged group, not create a second disclosure");
      }
      if (created.length > 0) {
        throw new Error("Expected no new live tool group to be created during the resolve or subsequent result");
      }
    }

    // @spec CHAT-API-024 — A single non-pending tool card precedes a resolved
    // confirmation, so the two should land in one new group instead of leaving
    // the resolved card standalone between the existing card and the next run.
    function testResolvedToolCardMergesWithPrecedingSingleCard() {
      const newGroupChildren = [];
      const summary = { textContent: "" };
      const newGroupCardContainer = {
        _children: newGroupChildren,
        append(card) {
          card.remove();
          newGroupChildren.push(card);
          card._parent = newGroupCardContainer;
        }
      };
      const messagesChildren = [];
      const messagesTarget = {
        _children: messagesChildren,
        get lastElementChild() { return messagesChildren[messagesChildren.length - 1] || null; },
        append(card) {
          card.remove();
          messagesChildren.push(card);
          card._parent = messagesTarget;
        },
        querySelector: () => null
      };
      function makeCard({ pending = false } = {}) {
        const card = {
          matches(selector) {
            if (selector === "[data-chat-tool-card]:not([data-chat-tool-pending])") return !pending;
            if (selector === "[data-chat-tool-pending]") return pending;
            return false;
          },
          querySelector(selector) {
            if (selector === "[data-chat-tool-card]:not([data-chat-tool-pending])") return pending ? null : card;
            return null;
          },
          closest(selector) {
            if (selector.includes("div.flex.justify-start") || selector.includes("details")) return card;
            return null;
          },
          remove() {
            if (card._parent && card._parent._children) {
              const children = card._parent._children;
              const i = children.indexOf(card);
              if (i >= 0) {
                children.splice(i, 1);
                card._parent = null;
              }
            }
          },
          replaceWith(replacement) {
            if (card._parent && card._parent._children) {
              const children = card._parent._children;
              const i = children.indexOf(card);
              if (i >= 0) {
                children[i] = replacement;
                replacement._parent = card._parent;
              }
            }
          },
          get previousElementSibling() {
            if (!card._parent || !card._parent._children) return null;
            const children = card._parent._children;
            const i = children.indexOf(card);
            return i > 0 ? children[i - 1] : null;
          },
          get parentElement() {
            return card._parent || null;
          }
        };
        return card;
      }
      const firstResultCard = makeCard();
      const pendingCard = makeCard({ pending: true });
      const resolvedCard = makeCard();
      const { controller } = makeController({
        messagesTarget,
        buildMessageElement: (html) => {
          if (html === "first-result") return firstResultCard;
          if (html === "pending") return pendingCard;
          if (html === "resolved") return resolvedCard;
          return null;
        },
        createLiveToolGroup: () => {
          const group = {
            matches: (selector) => selector === "[data-chat-tool-group]",
            querySelector(selector) {
              if (selector === "[data-chat-tool-group-cards]") return newGroupCardContainer;
              if (selector === "[data-chat-tool-group-summary]") return summary;
              return null;
            },
            querySelectorAll(selector) {
              if (selector === "[data-chat-tool-card]") return newGroupChildren;
              return [];
            }
          };
          return group;
        },
        scrollToBottom: () => {},
        streamEventMatches: () => true,
        messageElementById: () => pendingCard,
        element: { querySelector: () => null },
        toggleTyping: () => {},
        dispatchChatState: () => {}
      });

      controller.handleMessageToolResult({ html: "first-result" });
      controller.handleMessageToolConfirmation({ html: "pending", tool_name: "write_tool" });

      if (messagesChildren.length !== 2 || messagesChildren[1] !== pendingCard) {
        throw new Error("Expected the pending card to sit standalone after the single preceding card");
      }

      controller.handleMessageToolResolved({ html: "resolved", message_id: "pending-1" });

      if (messagesChildren.length !== 1) {
        throw new Error(`Expected the resolved card to merge with the preceding single card into one group, got ${messagesChildren.length} top-level entries`);
      }
      if (newGroupChildren.length !== 2 || summary.textContent !== "2 tool actions") {
        throw new Error(`Expected the new group to hold both the preceding card and the resolved card (2 cards), got ${newGroupChildren.length}`);
      }
      if (messagesChildren[0].matches("[data-chat-tool-group]") !== true) {
        throw new Error("Expected the merge to wrap the preceding single card in a fresh live tool group");
      }
    }

    function testMessageCompleteResetsStreamingState() {
      const { controller } = makeController({
        streaming: true,
        incrementTokenUsage: () => {},
        scrollToBottom: () => {},
        toggleTyping: () => {},
        setStatus: () => {},
        dispatchChatState: () => {},
        setBusy: function(busy) { this.streaming = busy; }
      });

      controller.handleMessageComplete({ message_id: "test-id", tokens: { input: 10, output: 5 } });

      if (controller.streaming) {
        throw new Error("Expected streaming to be false after message_complete");
      }
    }

    // @spec CHAT-API-022 — A terminal event must never leave an unpersisted
    // streaming bubble at the end of the transcript.
    function testMessageCompleteRemovesStreamingBubble() {
      let removedStreamId = null;
      const { controller } = makeController({
        incrementTokenUsage: () => {},
        scrollToBottom: () => {},
        toggleTyping: () => {},
        setStatus: () => {},
        setBusy: function(busy) { this.streaming = busy; },
        removeStreamingMessage: (streamId) => { removedStreamId = streamId; }
      });

      controller.handleMessageComplete({ message_id: "test-id", tokens: {} });

      if (removedStreamId !== "test-id") {
        throw new Error(`Expected message_complete to remove stream test-id, got ${removedStreamId}`);
      }
    }

    // @spec CHAT-API-022 — A fallback notice can remove the transient bubble
    // before completion, but the terminal event must still release the composer.
    function testMessageCompleteReleasesFallbackWithoutActiveStreamId() {
      const { controller } = makeController({
        currentStreamId: null,
        incrementTokenUsage: () => {},
        scrollToBottom: () => {},
        toggleTyping: () => {},
        setStatus: () => {},
        setBusy: function(busy) { this.streaming = busy; }
      });

      controller.handleMessageComplete({ message_id: "stream-1", tokens: {} });

      if (controller.streaming) {
        throw new Error("Expected fallback completion to release streaming when no active stream ID remains");
      }
    }

    // @spec CHAT-API-022 — Duplicate chunks and gaps are not safe to append:
    // an incomplete transient bubble is preferable to corrupting transcript text.
    function testMessageChunksRequireContiguousSequence() {
      const appended = [];
      let removedStreamId = null;
      const message = {};
      const { controller } = makeController({
        expectedStreamSequence: 1,
        ignoredStreamIds: new Set(),
        ensureAssistantMessage: () => message,
        messageControllerFor: () => ({ appendContent: (content) => appended.push(content) }),
        removeStreamingMessage: (streamId) => { removedStreamId = streamId; },
        scrollToBottom: () => {},
        setStatus: () => {}
      });

      controller.handleMessageChunk({ message_id: "test-id", sequence: 1, content: "first" });
      controller.handleMessageChunk({ message_id: "test-id", sequence: 1, content: "duplicate" });
      controller.handleMessageChunk({ message_id: "test-id", sequence: 3, content: "gap" });
      controller.handleMessageChunk({ message_id: "test-id", sequence: 2, content: "late" });

      if (appended.join("") !== "first") {
        throw new Error(`Expected only the contiguous chunk to append, got ${appended.join("")}`);
      }
      if (removedStreamId !== "test-id") {
        throw new Error("Expected a sequence gap to remove the transient bubble");
      }
    }

    // A send is tracked before the server has confirmed anything (message_start
    // travels over the same socket) so a later rejection — e.g. a token-limit
    // error — can restore what the user typed.
    function testSendMessageTracksPendingContentForRestoration() {
      const performed = [];
      const { controller } = makeController({
        streaming: false,
        subscription: { perform: (action, data) => performed.push({ action, data }) },
        setBusy: () => {}
      });

      controller.sendMessage({ detail: { content: "Hello there" } });

      if (controller.pendingContent !== "Hello there") {
        throw new Error(`Expected pendingContent to be tracked, got '${controller.pendingContent}'`);
      }
      if (performed.length !== 1 || performed[0].action !== "send_message") {
        throw new Error("Expected sendMessage to perform send_message over the subscription");
      }
    }

    // @spec ONBOARD-CHAT-017 — a custom first message uses the same send path
    // and must retire the empty-state prompts once ActionCable accepts it.
    function testCustomFirstMessageHidesStarterQuestions() {
      const classNames = new Set();
      const { controller } = makeController({
        streaming: false,
        subscription: { perform: () => true },
        setBusy: () => {},
        hasStarterQuestionsTarget: true,
        starterQuestionsTarget: { classList: {
          add: (name) => classNames.add(name),
          remove: (name) => classNames.delete(name)
        } }
      });

      controller.sendMessage({ detail: { content: "My own first question" } });

      if (!classNames.has("hidden")) {
        throw new Error("Expected a custom first message to hide starter questions");
      }
    }

    // @spec ONBOARD-CHAT-017 — starter questions are just another entry point
    // into the normal ActionCable submission, with the existing streaming lock
    // preventing duplicate turns. The question text comes from the button's
    // visible label, the single source of truth.
    function testStarterQuestionSubmitsOnceAndReturnsAfterFailure() {
      const performed = [];
      const classNames = new Set();
      const { controller } = makeController({
        hasInputTarget: true,
        inputTarget: { value: "", dispatchEvent: () => {} },
        streaming: false,
        subscription: { perform: (action, data) => performed.push({ action, data }) },
        setBusy: (busy) => { controller.streaming = busy; },
        hasStarterQuestionsTarget: true,
        starterQuestionsTarget: { classList: {
          add: (name) => classNames.add(name),
          remove: (name) => classNames.delete(name)
        } },
        toggleTyping: () => {},
        setStatus: () => {},
        removePendingAssistantMessage: () => {}
      });
      // The rendered label carries surrounding whitespace; sendMessage trims it.
      const event = { currentTarget: { textContent: "\\n  Help me set up my first project\\n" } };

      controller.submitStarterQuestion(event);
      controller.submitStarterQuestion(event);

      if (performed.length !== 1 || performed[0].action !== "send_message" ||
          performed[0].data.content !== "Help me set up my first project") {
        throw new Error("Expected one trimmed starter-question submission through send_message");
      }
      if (!classNames.has("hidden")) throw new Error("Expected starter questions to hide while submitting");

      // A channel-level guard (rate limit, authorization, oversized content,
      // or the unexpected-error rescue) rejects before the user message is
      // persisted and marks the error retryable — no limit_type involved.
      controller.handleError({ message_id: "test-id", message: "Submission failed", retryable: true });
      if (classNames.has("hidden")) throw new Error("Expected starter questions to return after a failed submission");
      if (controller.inputTarget.value !== "") throw new Error("A rejected starter must leave the composer empty");

      controller.submitStarterQuestion(event);
      controller.handleMessageComplete({});
      if (performed.length !== 2 || !classNames.has("hidden") || controller.inputTarget.value !== "") {
        throw new Error("Expected one successful button retry without a duplicate draft");
      }
    }

    // @spec ONBOARD-CHAT-017 — ActionCable's perform returns false when the
    // socket is not open, so the command never leaves the browser and no
    // server error event will come back to restore the choices. The client
    // must recover locally: release the busy lock and keep the prompts visible
    // as the retry affordance, without clobbering any draft in the composer.
    function testStarterQuestionTransportFailureKeepsRetryAffordance() {
      withWindowEvent(() => {
        const classNames = new Set();
        let composer = "an unsent draft";
        const { controller } = makeController({
          streaming: false,
          subscription: { perform: () => false },
          setBusy: (busy) => { controller.streaming = busy; },
          hasStarterQuestionsTarget: true,
          starterQuestionsTarget: { classList: {
            add: (name) => classNames.add(name),
            remove: (name) => classNames.delete(name)
          } },
          hasInputTarget: true,
          inputTarget: {
            set value(v) { composer = v; },
            get value() { return composer; },
            dispatchEvent: () => {}
          },
          toggleTyping: () => {},
          setStatus: () => {},
          removePendingAssistantMessage: () => {}
        });
        const event = { currentTarget: { textContent: "What can Paid do?" } };

        controller.submitStarterQuestion(event);

        if (classNames.has("hidden")) {
          throw new Error("Expected starter questions to stay visible when the send never left the browser");
        }
        if (controller.streaming) {
          throw new Error("Expected the busy lock to release so the undelivered send stays retryable");
        }
        if (composer !== "an unsent draft") {
          throw new Error("Expected the composer draft to survive an undelivered starter-question send");
        }

        // Once the socket is back, a retry reaches the server exactly once.
        const performed = [];
        controller.subscription = { perform: (action, data) => performed.push({ action, data }) };
        controller.submitStarterQuestion(event);
        if (performed.length !== 1 || performed[0].action !== "send_message") {
          throw new Error("Expected the recovered controller to allow a fresh submission");
        }
        if (!classNames.has("hidden")) {
          throw new Error("Expected starter questions to hide once the retry reached the server");
        }
      });
    }

    // @spec ONBOARD-CHAT-017 — ActionCable leaves the socket open after a
    // subscription rejection, so perform() can report success even though no
    // channel can receive the command. A later click must recover locally and
    // preserve the empty-state retry affordance.
    function testStarterQuestionAfterSubscriptionRejectionKeepsRetryAffordance() {
      const classNames = new Set();
      let performCount = 0;
      const { controller } = makeController({
        streaming: false,
        subscription: { perform: () => { performCount += 1; return true; } },
        setBusy: (busy) => { controller.streaming = busy; },
        hasStarterQuestionsTarget: true,
        starterQuestionsTarget: { classList: {
          add: (name) => classNames.add(name),
          remove: (name) => classNames.delete(name)
        } },
        toggleTyping: () => {},
        setStatus: () => {},
        showProgress: () => {},
        showFailure: () => {},
        removePendingAssistantMessage: () => {}
      });
      const event = { currentTarget: { textContent: "What's left to set up?" } };

      controller.handleRejected();
      controller.submitStarterQuestion(event);

      if (performCount !== 0) {
        throw new Error("Expected no send after the channel subscription was rejected");
      }
      if (classNames.has("hidden")) {
        throw new Error("Expected starter questions to remain visible after subscription rejection");
      }
      if (controller.streaming) {
        throw new Error("Expected subscription rejection to leave the send controls retryable");
      }
    }

    // @spec ONBOARD-CHAT-017 — sendMessage reports delivery on the event so
    // chat-input#send only clears the composer once the command actually left
    // the browser, keeping a typed draft retryable after an undelivered send.
    function testSendMessageReportsDeliveryOnEvent() {
      const delivered = { detail: { content: "Delivered message" } };
      const { controller: okController } = makeController({
        streaming: false,
        subscription: { perform: () => true },
        setBusy: () => {}
      });
      okController.sendMessage(delivered);
      if (delivered.detail.delivered !== true) {
        throw new Error("Expected a delivered send to mark the event delivered");
      }

      const undelivered = { detail: { content: "Undelivered message" } };
      const { controller: downController } = makeController({
        streaming: false,
        subscription: { perform: () => false },
        setBusy: (busy) => { downController.streaming = busy; },
        setStatus: () => {},
        showFailure: () => {}
      });
      downController.sendMessage(undelivered);
      if (undelivered.detail.delivered !== false) {
        throw new Error("Expected an undelivered send to mark the event undelivered");
      }
    }

    // A rejected send (e.g. a token-limit error) must not silently discard the
    // user's typed text — chat-input#send already cleared the textarea
    // optimistically, so handleError has to put it back. The server marks such
    // pre-persistence rejections retryable (the token-limit broadcast also
    // carries limit_type for display), so the input's text was never
    // persisted/rendered elsewhere.
    function testHandleErrorRestoresPendingContentIntoInput() {
      withWindowEvent(() => {
        let restoredValue = null;
        const dispatchedEvents = [];
        const { controller } = makeController({
          pendingContent: "Draft message",
          hasInputTarget: true,
          inputTarget: {
            set value(v) { restoredValue = v; },
            get value() { return restoredValue; },
            dispatchEvent: (event) => dispatchedEvents.push(event.type)
          },
          setBusy: () => {},
          toggleTyping: () => {},
          setStatus: () => {},
          removePendingAssistantMessage: () => {}
        });

        controller.handleError({
          message_id: "test-id",
          message: "Chat token limit reached (session): 5000000 tokens",
          limit_type: "session",
          retryable: true
        });

        if (restoredValue !== "Draft message") {
          throw new Error(`Expected input value to be restored, got '${restoredValue}'`);
        }
        if (controller.pendingContent !== null) {
          throw new Error("Expected pendingContent to be cleared after restoring it");
        }
        if (!dispatchedEvents.includes("input")) {
          throw new Error("Expected an input event so chat-input resizes and updates the char count");
        }
      });
    }

    // @spec ONBOARD-CHAT-017 — a retryable rejection must not overwrite text
    // entered after the rejected starter question was submitted.
    function testHandleErrorPreservesNewComposerDraft() {
      withWindowEvent(() => {
        let composerValue = "A newer draft";
        const { controller } = makeController({
          streaming: false,
          subscription: { perform: () => true },
          hasInputTarget: true,
          inputTarget: {
            set value(v) { composerValue = v; },
            get value() { return composerValue; },
            dispatchEvent: () => { throw new Error("Expected no input event when preserving a newer draft"); }
          },
          setBusy: () => {},
          toggleTyping: () => {},
          setStatus: () => {},
          removePendingAssistantMessage: () => {}
        });

        controller.submitStarterQuestion({ currentTarget: { textContent: "Help me set up my first project" } });
        controller.handleError({ message: "Rate limit exceeded", retryable: true });

        if (composerValue !== "A newer draft") {
          throw new Error(`Expected the newer draft to remain untouched, got '${composerValue}'`);
        }
        if (controller.pendingContent !== null) {
          throw new Error("Expected no pending composer text for a starter question");
        }
      });
    }

    function testHandleErrorNoOpsWithoutPendingContent() {
      withWindowEvent(() => {
        let restoredValue = "unchanged";
        const { controller } = makeController({
          pendingContent: null,
          hasInputTarget: true,
          inputTarget: {
            set value(v) { restoredValue = v; },
            get value() { return restoredValue; },
            dispatchEvent: () => { throw new Error("Expected no dispatch when there is no pending content"); }
          },
          setBusy: () => {},
          toggleTyping: () => {},
          setStatus: () => {},
          removePendingAssistantMessage: () => {}
        });

        controller.handleError({ message_id: "test-id", message: "boom", retryable: true });

        if (restoredValue !== "unchanged") {
          throw new Error("Expected no restoration when there is no pending content");
        }
      });
    }

    // Mid-loop failures (provider fallback exhaustion, rate limits, unexpected
    // errors) fire after persist_user_message already broadcast the user's
    // message via message_created — restoring here would duplicate it in the
    // input. These errors never carry retryable, so they must not restore.
    function testHandleErrorDoesNotRestoreWithoutRetryable() {
      withWindowEvent(() => {
        let restoredValue = "unchanged";
        const { controller } = makeController({
          pendingContent: "Already rendered as a message",
          hasInputTarget: true,
          inputTarget: {
            set value(v) { restoredValue = v; },
            get value() { return restoredValue; },
            dispatchEvent: () => { throw new Error("Expected no dispatch when the error is not retryable"); }
          },
          setBusy: () => {},
          toggleTyping: () => {},
          setStatus: () => {},
          removePendingAssistantMessage: () => {}
        });

        controller.handleError({ message_id: "test-id", message: "Provider unavailable" });

        if (restoredValue !== "unchanged") {
          throw new Error("Expected no restoration for an error that is not retryable");
        }
        if (controller.pendingContent !== "Already rendered as a message") {
          throw new Error("Expected pendingContent to be left untouched when restoration is skipped");
        }
      });
    }

    // @spec ONBOARD-CHAT-017 — a channel-level guard (rate limit, authorization,
    // oversized content, or the unexpected-error rescue) rejects before the user
    // message is persisted and carries no limit_type. The retryable flag alone
    // must restore both the onboarding starter questions and the typed draft so
    // a rate-limited first click keeps its retry affordance without a reload.
    function testHandleErrorRestoresRetryAffordanceForChannelRejection() {
      withWindowEvent(() => {
        const classNames = new Set();
        let restoredValue = null;
        const { controller } = makeController({
          pendingContent: "My custom question",
          hasStarterQuestionsTarget: true,
          starterQuestionsTarget: { classList: {
            add: (name) => classNames.add(name),
            remove: (name) => classNames.delete(name)
          } },
          hasInputTarget: true,
          inputTarget: {
            set value(v) { restoredValue = v; },
            get value() { return restoredValue; },
            dispatchEvent: () => {}
          },
          setBusy: () => {},
          toggleTyping: () => {},
          setStatus: () => {},
          removePendingAssistantMessage: () => {}
        });
        // The starter questions were hidden by the optimistic send.
        classNames.add("hidden");

        controller.handleError({ message: "Rate limit exceeded", retryable: true });

        if (classNames.has("hidden")) {
          throw new Error("Expected a retryable channel rejection to restore the starter questions");
        }
        if (restoredValue !== "My custom question") {
          throw new Error("Expected a retryable channel rejection to restore the composer draft");
        }
      });
    }

    // @spec ONBOARD-CHAT-017 — once a user turn has been rendered (message_created
    // with role "user"), a later retryable rejection (e.g. a pre-persist
    // token-limit check on a second send) must NOT resurrect the starter
    // questions: the session now has a user message, so re-showing them would
    // contradict the spec and invite a duplicate send. The composer draft still
    // restores for those errors; only the prompts stay hidden.
    function testHandleErrorKeepsQuestionsHiddenAfterUserTurn() {
      withWindowEvent(() => {
        const classNames = new Set();
        let restoredValue = null;
        const { controller } = makeController({
          pendingContent: "A second message",
          hasStarterQuestionsTarget: true,
          starterQuestionsTarget: { classList: {
            add: (name) => classNames.add(name),
            remove: (name) => classNames.delete(name)
          } },
          hasInputTarget: true,
          inputTarget: {
            set value(v) { restoredValue = v; },
            get value() { return restoredValue; },
            dispatchEvent: () => {}
          },
          messagesTarget: {
            querySelector: () => null,
            querySelectorAll: () => [],
            append: () => {}
          },
          buildMessageElement: (html) => html ? { outerHTML: html, matches: () => false, querySelector: () => null } : null,
          setBusy: () => {},
          toggleTyping: () => {},
          setStatus: () => {},
          scrollToBottom: () => {},
          removePendingAssistantMessage: () => {}
        });

        // A user turn sent from another tab must hide the prompts here too.
        controller.handleMessageCreated({ html: "<article>user</article>", role: "user", message_id: "u1" });
        if (!classNames.has("hidden")) throw new Error("Expected the broadcast to hide starter questions");
        if (!controller.userTurnRendered) {
          throw new Error("Expected a rendered user turn to set userTurnRendered");
        }

        controller.handleError({ message: "Rate limit exceeded", retryable: true });

        if (!classNames.has("hidden")) {
          throw new Error("Expected the starter questions to stay hidden once a user turn exists");
        }
        if (restoredValue !== "A second message") {
          throw new Error("Expected the composer draft to still restore for a retryable error");
        }
      });
    }

    // Success paths (turn completed, or paused for tool approval) must clear
    // pendingContent — otherwise a later, unrelated error would resurrect
    // already-sent text into the input.
    function testMessageCompleteClearsPendingContent() {
      const { controller } = makeController({
        pendingContent: "Already sent",
        incrementTokenUsage: () => {},
        scrollToBottom: () => {},
        toggleTyping: () => {},
        setStatus: () => {},
        dispatchChatState: () => {},
        setBusy: function(busy) { this.streaming = busy; }
      });

      controller.handleMessageComplete({ message_id: "test-id", tokens: { input: 10, output: 5 } });

      if (controller.pendingContent !== null) {
        throw new Error("Expected pendingContent to be cleared after message_complete");
      }
    }

    function testToolConfirmationClearsPendingContent() {
      const { controller } = makeController({
        pendingContent: "Already sent",
        setBusy: () => {},
        toggleTyping: () => {},
        setStatus: () => {},
        scrollToBottom: () => {}
      });

      controller.handleMessageToolConfirmation({ stream_message_id: "test-id", tool_name: "trigger_agent_run" });

      if (controller.pendingContent !== null) {
        throw new Error("Expected pendingContent to be cleared after a tool confirmation pause");
      }
    }

    function testToolEventsDoNotResetStreamingBeforeComplete() {
      const { controller, appended } = makeController({ streaming: true });

      controller.handleMessageToolCall({ html: "<div>call</div>", tool_name: "run_query" });
      controller.handleMessageToolResult({ html: "<div>result</div>" });

      if (!controller.streaming) {
        throw new Error("Expected streaming to remain true through tool call and result — only message_complete should reset it");
      }

      if (appended.length !== 2) {
        throw new Error(`Expected 2 appended elements (call + result), got ${appended.length}`);
      }
    }

    function testHandleEventDispatchesToolCall() {
      const dispatched = [];
      const { controller } = makeController();
      controller.handleMessageToolCall = (data) => dispatched.push({ handler: "tool_call", data });
      controller.handleMessageToolResult = (data) => dispatched.push({ handler: "tool_result", data });

      controller.handleEvent({ type: "message_tool_call", html: "<div/>", tool_name: "x" });
      controller.handleEvent({ type: "message_tool_result", html: "<div/>" });

      if (dispatched.length !== 2) {
        throw new Error(`Expected 2 dispatched events, got ${dispatched.length}`);
      }
      if (dispatched[0].handler !== "tool_call") {
        throw new Error(`Expected first dispatch to be 'tool_call', got '${dispatched[0].handler}'`);
      }
      if (dispatched[1].handler !== "tool_result") {
        throw new Error(`Expected second dispatch to be 'tool_result', got '${dispatched[1].handler}'`);
      }
    }

    // @spec ONBOARD-CHAT-003 — An asynchronously rejected key returns the
    // user to the still-active onboarding retry form before the session closes.
    function testOnboardingRetryRedirectsToTheApiKeyForm() {
      const originalWindow = globalThis.window;
      let redirectedTo = null;
      globalThis.window = { location: { assign: (url) => { redirectedTo = url; } } };

      try {
        const { controller, statusMessages } = makeController();
        controller.handleEvent({
          type: "onboarding_retry",
          message: "That API key was rejected. Please try another key.",
          redirect_url: "/onboarding?onboarding_retry=invalid"
        });

        if (redirectedTo !== "/onboarding?onboarding_retry=invalid") {
          throw new Error(`Expected onboarding retry redirect, got ${redirectedTo}`);
        }
        if (statusMessages[statusMessages.length - 1] !== "That API key was rejected. Please try another key.") {
          throw new Error("Expected onboarding retry to surface its failure message");
        }
      } finally {
        globalThis.window = originalWindow;
      }
    }

    function testFallbackNoticeRemovesStaleToolCards() {
      const removed = [];
      const { controller, appended } = makeController({
        buildMessageElement: (html) => html ? { outerHTML: html, remove: () => { removed.push(html); }, matches: () => false, querySelector: () => null } : null
      });

      controller.handleMessageStart({ message_id: "stream-1", model: "gpt-4o" });
      controller.handleMessageToolCall({ html: "<div>tool-call</div>", tool_name: "search" });
      controller.handleMessageToolResult({ html: "<div>tool-result</div>" });

      if (appended.length !== 2) {
        throw new Error(`Expected 2 appended tool cards before fallback, got ${appended.length}`);
      }

      // A fallback notice must tear down the failed attempt's tool cards along
      // with the in-flight assistant bubble — otherwise the UI keeps showing
      // tool activity whose backing rows FallbackLoop#discard_partial_attempt
      // deleted.
      controller.handleMessageCreated({ html: "<div>fallback notice</div>", fallback_notice: true });

      if (removed.length !== 2) {
        throw new Error(`Expected both stale tool cards removed on fallback notice, got ${removed.length}`);
      }

      if ((controller.currentAttemptToolCards || []).length !== 0) {
        throw new Error("Expected tracked tool cards to be cleared after fallback notice");
      }
    }

    // @spec CHAT-API-022 — The fallback attempt uses the same stream ID and
    // sequence, so it must continue rendering after stale artifacts are removed.
    function testFallbackNoticeKeepsStreamActiveForReplacementChunks() {
      const appended = [];
      const message = {};
      const { controller } = makeController({
        expectedStreamSequence: 1,
        ignoredStreamIds: new Set(),
        ensureAssistantMessage: () => message,
        messageControllerFor: () => ({ appendContent: (content) => appended.push(content) }),
        removeStreamingMessage: () => {},
        scrollToBottom: () => {},
        setStatus: () => {}
      });

      controller.removeCurrentAttemptArtifacts();
      controller.handleMessageChunk({ message_id: "test-id", sequence: 1, content: "Fallback answer" });

      if (controller.currentStreamId !== "test-id") {
        throw new Error("Expected fallback cleanup to retain the active stream ID");
      }
      if (appended.join("") !== "Fallback answer") {
        throw new Error(`Expected fallback chunk to render, got ${appended.join("")}`);
      }
    }

    function testRegularMessageCreatedKeepsAttemptToolCards() {
      const removed = [];
      const { controller } = makeController({
        buildMessageElement: (html) => html ? { outerHTML: html, remove: () => { removed.push(html); }, matches: () => false, querySelector: () => null } : null
      });

      controller.handleMessageStart({ message_id: "stream-1", model: "gpt-4o" });
      controller.handleMessageToolCall({ html: "<div>tool-call</div>", tool_name: "search" });
      controller.handleMessageCreated({ html: "<div>assistant reply</div>" });

      if (removed.length !== 0) {
        throw new Error(`Expected tool cards to survive a non-fallback message_created, removed ${removed.length}`);
      }
    }

    function testCapabilityChangedUpdatesPanelIconAndActions() {
      const actions = [];
      const repos = [];
      let iconClassName = "";
      let iconSetAttributeCalls = 0;
      const { controller, statusMessages } = makeController({
        capabilityBadgeTargets: [ { textContent: "", className: "", dataset: {} } ],
        capabilityPanelTargets: [ { dataset: {} } ],
        capabilityLabelTargets: [ { textContent: "" } ],
        capabilityIconTargets: [ {
          get className() {
            throw new Error("SVG className setter should not be used");
          },
          setAttribute(name, value) {
            if (name !== "class") {
              throw new Error(`Expected setAttribute to target class, got ${name}`);
            }

            iconSetAttributeCalls += 1;
            iconClassName = value;
          }
        } ],
        updateCapabilityActions: (capability) => actions.push(capability),
        updateCapabilityRepos: (entries) => repos.push(entries),
        setStatus: (message) => statusMessages.push(message)
      });

      controller.handleCapabilityChanged({
        container_capability: "ready",
        container_capability_label: "Workspace ready",
        cloned_repos: [ { project_id: 1, project_name: "Repo" } ]
      });

      if (controller.capabilityBadgeTargets[0].textContent !== "Workspace ready") {
        throw new Error(`Expected capability badge text to update, saw '${controller.capabilityBadgeTargets[0].textContent}'`);
      }

      if (controller.capabilityBadgeTargets[0].dataset.capability !== "ready") {
        throw new Error(`Expected capability badge dataset to update, saw '${controller.capabilityBadgeTargets[0].dataset.capability}'`);
      }

      if (!controller.capabilityBadgeTargets[0].className.includes("bg-green-100")) {
        throw new Error(`Expected capability badge classes to switch to ready, saw '${controller.capabilityBadgeTargets[0].className}'`);
      }

      if (controller.capabilityPanelTargets[0].dataset.chatCapability !== "ready") {
        throw new Error(`Expected capability panel dataset to update, saw '${controller.capabilityPanelTargets[0].dataset.chatCapability}'`);
      }

      if (controller.capabilityLabelTargets[0].textContent !== "Workspace ready") {
        throw new Error(`Expected capability label text to update, saw '${controller.capabilityLabelTargets[0].textContent}'`);
      }

      if (iconSetAttributeCalls !== 1) {
        throw new Error(`Expected capability icon classes to be set once, saw ${iconSetAttributeCalls}`);
      }

      if (iconClassName !== "h-4 w-4 text-green-500 fill-current") {
        throw new Error(`Expected capability icon classes to switch to ready, saw '${iconClassName}'`);
      }

      if (actions.length !== 1 || actions[0] !== "ready") {
        throw new Error(`Expected capability actions to update once with 'ready', saw ${JSON.stringify(actions)}`);
      }

      if (repos.length !== 1 || repos[0].length !== 1) {
        throw new Error(`Expected capability repos to update once, saw ${JSON.stringify(repos)}`);
      }

      if (statusMessages[statusMessages.length - 1] !== "Workspace ready") {
        throw new Error(`Expected ready capability to set a ready status message, saw '${statusMessages[statusMessages.length - 1]}'`);
      }
    }

    function testSystemNoticeReplacementTargetsTopLevelElement() {
      const replacement = { outerHTML: "<details>replacement</details>" };
      let replacedWith = null;
      const renderedRoot = {
        replaceWith: (element) => { replacedWith = element; }
      };
      const messageElement = {
        closest: (selector) => selector === "details, div.flex.justify-start, div.justify-end, div.justify-center" ? renderedRoot : null
      };
      const { controller } = makeController({
        buildMessageElement: () => replacement,
        messageElementById: () => messageElement,
        scrollToBottom: () => {}
      });

      controller.handleMessageCreated({ html: replacement.outerHTML, message_id: "system-1" });

      if (replacedWith !== replacement) {
        throw new Error("Expected handleMessageCreated to replace the top-level rendered system notice element");
      }
    }

    function testSystemNoticeDeletionTargetsTopLevelElement() {
      let removed = false;
      const renderedRoot = {
        remove: () => { removed = true; }
      };
      const messageElement = {
        closest: (selector) => selector === "details, div.flex.justify-start, div.justify-end, div.justify-center" ? renderedRoot : null
      };
      const { controller } = makeController({
        messageElementById: () => messageElement
      });

      controller.handleMessageDeleted({ message_id: "system-1" });

      if (!removed) {
        throw new Error("Expected handleMessageDeleted to remove the top-level rendered system notice element");
      }
    }

    function testSmoothScrollToAnimatesContainer() {
      let scrollTop = 0;
      const { controller } = makeController({
        containerTarget: {
          get scrollTop() { return scrollTop; },
          set scrollTop(v) { scrollTop = v; },
          scrollHeight: 1000,
          clientHeight: 200
        }
      });

      withMatchMedia(false, () => withMockedTimers(() => controller.smoothScrollTo(1000)));

      if (Math.abs(scrollTop - 1000) > 1) {
        throw new Error(`Expected scrollTop to animate to ~1000, got ${scrollTop}`);
      }
    }

    function testSmoothScrollToNoOpForZeroDistance() {
      let sets = 0;
      const { controller } = makeController({
        containerTarget: {
          get scrollTop() { return 500; },
          set scrollTop(v) { sets += 1; },
          scrollHeight: 1000,
          clientHeight: 200
        }
      });

      withMatchMedia(false, () => withMockedTimers(() => controller.smoothScrollTo(500)));

      if (sets !== 0) {
        throw new Error(`Expected no scrollTop writes when distance is 0, got ${sets}`);
      }
    }

    function testSmoothScrollToJumpsInstantlyWhenReducedMotionPreferred() {
      let scrollTop = 0;
      const { controller } = makeController({
        containerTarget: {
          get scrollTop() { return scrollTop; },
          set scrollTop(v) { scrollTop = v; },
          scrollHeight: 1000,
          clientHeight: 200
        }
      });

      withMatchMedia(true, () => controller.smoothScrollTo(1000));

      if (scrollTop !== 1000) {
        throw new Error(`Expected reduced-motion scroll to jump instantly to 1000, got ${scrollTop}`);
      }
    }

    function testScrollToInputScrollsToBottom() {
      let scrolledTo = null;
      const { controller } = makeController({
        containerTarget: { scrollTop: 0, scrollHeight: 800, clientHeight: 200 }
      });
      controller.smoothScrollTo = (target) => { scrolledTo = target; };

      controller.scrollToInput();

      if (scrolledTo !== 800) {
        throw new Error(`Expected scrollToInput to target scrollHeight (800), got ${scrolledTo}`);
      }
    }

    function testScrollToTopScrollsToZero() {
      let scrolledTo = null;
      const { controller } = makeController({
        containerTarget: { scrollTop: 400, scrollHeight: 800, clientHeight: 200 }
      });
      controller.smoothScrollTo = (target) => { scrolledTo = target; };

      controller.scrollToTop();

      if (scrolledTo !== 0) {
        throw new Error(`Expected scrollToTop to target 0, got ${scrolledTo}`);
      }
    }

    // @spec CHAT-SCROLL-001 — The top-bar "Jump to latest" button and the
    // sticky jump-to-last-response button both smooth-scroll to the top of
    // the last assistant text message. The target is the container-relative
    // scrollTop of the anchor (not offsetTop, which is unreliable through
    // nested wrappers, and not scrollHeight, which would jump past tool
    // calls appended after the response).
    function testScrollToLatestResponseSmoothScrollsToAnchor() {
      const anchor = { getBoundingClientRect: () => ({ top: 250 }) };
      let scrolledTo = null;
      const { controller } = makeController({
        containerTarget: {
          get scrollTop() { return 100; },
          set scrollTop(v) {},
          scrollHeight: 1500,
          clientHeight: 400,
          getBoundingClientRect: () => ({ top: 50 })
        },
        messagesTarget: {
          querySelectorAll: () => [ anchor ],
          append: () => {}
        }
      });
      controller.smoothScrollTo = (target) => { scrolledTo = target; };

      controller.scrollToLatestResponse();

      // scrollTop (100) + (anchorRect.top 250 - containerRect.top 50) = 300
      if (scrolledTo !== 300) {
        throw new Error(`Expected scrollToLatestResponse to target 300 (container-relative anchor offset), got ${scrolledTo}`);
      }
    }

    // @spec CHAT-SCROLL-001 — Temporary streaming bubbles have no persisted
    // message id and must never become the Jump to latest anchor.
    function testLastAssistantTextResponseExcludesStreamingBubbles() {
      const persisted = { id: "persisted" };
      let selector = null;
      const { controller } = makeController({
        messagesTarget: {
          querySelectorAll: (value) => {
            selector = value;
            return [ persisted ];
          },
          append: () => {}
        }
      });

      if (controller.lastAssistantTextResponse() !== persisted) {
        throw new Error("Expected the persisted assistant response to be the anchor");
      }
      if (!selector.includes("[data-message-id]")) {
        throw new Error(`Expected persisted-message selector, got ${selector}`);
      }
    }

    // @spec CHAT-SCROLL-001 — A new chat or one whose last turn is a user
    // message has no assistant text yet; the click still does something
    // useful by landing on the bottom of the transcript (same target as
    // "Jump to input").
    function testScrollToLatestResponseFallsBackToBottom() {
      let scrolledTo = null;
      const { controller } = makeController({
        containerTarget: { scrollTop: 0, scrollHeight: 800, clientHeight: 200 },
        messagesTarget: {
          querySelectorAll: () => [],
          append: () => {}
        }
      });
      controller.smoothScrollTo = (target) => { scrolledTo = target; };

      controller.scrollToLatestResponse();

      if (scrolledTo !== 800) {
        throw new Error(`Expected scrollToLatestResponse to fall back to scrollHeight (800), got ${scrolledTo}`);
      }
    }

    // @spec CHAT-SCROLL-001 — The on-load jump is instant: it assigns
    // containerTarget.scrollTop directly so the user lands on the latest
    // response without seeing an animated scroll on every chat load.
    function testJumpToLatestResponseOnLoadSetsScrollTopInstantly() {
      const anchor = { getBoundingClientRect: () => ({ top: 300 }) };
      let scrollTopWrites = 0;
      let lastScrollTop = null;
      const { controller } = makeController({
        containerTarget: {
          get scrollTop() { return 0; },
          set scrollTop(v) { scrollTopWrites += 1; lastScrollTop = v; },
          scrollHeight: 1500,
          clientHeight: 400,
          getBoundingClientRect: () => ({ top: 100 })
        },
        messagesTarget: {
          querySelectorAll: () => [ anchor ],
          append: () => {}
        }
      });
      // Pin Turbo to an advance action so we exercise the forward-nav path
      // without polluting other tests in this run.
      const origTurbo = globalThis.Turbo;

      try {
        globalThis.Turbo = { navigator: { currentVisit: { action: "advance" } } };
        controller.jumpToLatestResponseOnLoad();
      } finally {
        globalThis.Turbo = origTurbo;
      }

      if (scrollTopWrites !== 1) {
        throw new Error(`Expected exactly one scrollTop write for the on-load jump, got ${scrollTopWrites}`);
      }
      // 0 + (300 - 100) = 200
      if (lastScrollTop !== 200) {
        throw new Error(`Expected on-load jump to set scrollTop to 200, got ${lastScrollTop}`);
      }
    }

    // @spec CHAT-SCROLL-001 — Descendant chat-message controllers connect
    // after chat and replace their placeholder text with rendered markdown.
    // Defer the initial measurement one frame so layout shifts above the last
    // response cannot leave its opening outside the viewport.
    function testConnectDefersInitialJumpUntilAfterChildControllersRender() {
      const { controller } = makeController({ sessionIdValue: 42 });
      const origWindow = globalThis.window;
      const origRAF = globalThis.requestAnimationFrame;
      let scheduledJump = null;
      let jumps = 0;

      try {
        globalThis.window = { addEventListener() {} };
        globalThis.requestAnimationFrame = (callback) => {
          scheduledJump = callback;
          return 1;
        };
        controller.updateViewportHeight = () => {};
        controller.handleScroll = () => {};
        controller.jumpToLatestResponseOnLoad = () => { jumps += 1; };

        controller.connect();

        if (jumps !== 0 || !scheduledJump) {
          throw new Error("Expected connect to defer the initial jump by one animation frame");
        }

        scheduledJump();
      } finally {
        globalThis.window = origWindow;
        globalThis.requestAnimationFrame = origRAF;
      }

      if (jumps !== 1) {
        throw new Error(`Expected the deferred frame to perform one initial jump, got ${jumps}`);
      }
    }

    // @spec CHAT-SCROLL-001 — Leaving a chat records the overflow
    // container's position under its session-scoped key so a later Turbo
    // restoration can return the reader to the same place.
    function testDisconnectRemembersTranscriptScrollPosition() {
      const writes = [];
      const { controller } = makeController({
        sessionIdValue: 42,
        containerTarget: { scrollTop: 475 },
        subscription: { unsubscribe() {} },
        boundUpdateViewportHeight: () => {}
      });
      const origWindow = globalThis.window;
      const origSessionStorage = globalThis.sessionStorage;

      try {
        globalThis.window = { removeEventListener() {} };
        globalThis.sessionStorage = {
          setItem: (key, value) => writes.push({ key, value })
        };
        controller.disconnect();
      } finally {
        globalThis.window = origWindow;
        globalThis.sessionStorage = origSessionStorage;
      }

      if (writes.length !== 1 || writes[0].key !== "paid:chat-scroll:42" || writes[0].value !== "475") {
        throw new Error(`Expected disconnect to save scrollTop 475 for session 42, got ${JSON.stringify(writes)}`);
      }
    }

    // @spec CHAT-SCROLL-001 — Turbo restores the document scroll position,
    // but not this overflow container. A restoration visit must recover the
    // saved container position rather than showing the oldest transcript
    // messages or jumping to the latest response.
    function testJumpToLatestResponseOnLoadRestoresTranscriptPosition() {
      const anchor = { getBoundingClientRect: () => ({ top: 300 }) };
      let scrollTopWrites = 0;
      let lastScrollTop = null;
      const { controller } = makeController({
        sessionIdValue: 42,
        containerTarget: {
          get scrollTop() { return 0; },
          set scrollTop(v) { scrollTopWrites += 1; lastScrollTop = v; },
          scrollHeight: 1500,
          clientHeight: 400,
          getBoundingClientRect: () => ({ top: 100 })
        },
        messagesTarget: {
          querySelectorAll: () => [ anchor ],
          append: () => {}
        }
      });
      const origTurbo = globalThis.Turbo;
      const origSessionStorage = globalThis.sessionStorage;

      try {
        globalThis.Turbo = { navigator: { currentVisit: { action: "restore" } } };
        globalThis.sessionStorage = {
          getItem: (key) => key === "paid:chat-scroll:42" ? "475" : null
        };
        controller.jumpToLatestResponseOnLoad();
      } finally {
        globalThis.Turbo = origTurbo;
        globalThis.sessionStorage = origSessionStorage;
      }

      if (scrollTopWrites !== 1 || lastScrollTop !== 475) {
        throw new Error(`Expected Turbo restoration to recover scrollTop 475, got ${lastScrollTop}`);
      }
    }

    // @spec CHAT-SCROLL-001 — A restoration in another tab (or after storage
    // fails) has no session-scoped position to restore. Treat the absent value
    // as absent rather than Number(null) = 0, then use the ordinary latest
    // response target so the user does not land at the oldest messages.
    function testJumpToLatestResponseOnLoadFallsBackWhenTranscriptPositionIsMissing() {
      const anchor = { getBoundingClientRect: () => ({ top: 300 }) };
      let lastScrollTop = null;
      const { controller } = makeController({
        sessionIdValue: 42,
        containerTarget: {
          get scrollTop() { return 0; },
          set scrollTop(v) { lastScrollTop = v; },
          scrollHeight: 1500,
          clientHeight: 400,
          getBoundingClientRect: () => ({ top: 100 })
        },
        messagesTarget: {
          querySelectorAll: () => [ anchor ],
          append: () => {}
        }
      });
      const origTurbo = globalThis.Turbo;
      const origSessionStorage = globalThis.sessionStorage;

      try {
        globalThis.Turbo = { navigator: { currentVisit: { action: "restore" } } };
        globalThis.sessionStorage = { getItem: () => null };
        controller.jumpToLatestResponseOnLoad();
      } finally {
        globalThis.Turbo = origTurbo;
        globalThis.sessionStorage = origSessionStorage;
      }

      if (lastScrollTop !== 200) {
        throw new Error(`Expected a missing restoration position to jump to latest response at 200, got ${lastScrollTop}`);
      }
    }

    // @spec CHAT-SCROLL-001 — A chat with no assistant text yet (new chat,
    // or one ending in a user message) jumps to the bottom on load, same
    // as the button-click fallback.
    function testJumpToLatestResponseOnLoadFallsBackToBottom() {
      let lastScrollTop = null;
      const { controller } = makeController({
        containerTarget: {
          get scrollTop() { return 0; },
          set scrollTop(v) { lastScrollTop = v; },
          scrollHeight: 800,
          clientHeight: 200,
          getBoundingClientRect: () => ({ top: 0 })
        },
        messagesTarget: {
          querySelectorAll: () => [],
          append: () => {}
        }
      });
      const origTurbo = globalThis.Turbo;

      try {
        globalThis.Turbo = { navigator: { currentVisit: { action: "advance" } } };
        controller.jumpToLatestResponseOnLoad();
      } finally {
        globalThis.Turbo = origTurbo;
      }

      if (lastScrollTop !== 800) {
        throw new Error(`Expected on-load jump to fall back to scrollHeight (800), got ${lastScrollTop}`);
      }
    }

    // @spec CHAT-SCROLL-001 — A direct scrollTop assignment does not emit a
    // scroll event. The on-load fallback must therefore recalculate the
    // sticky control after arriving at the bottom, rather than leaving a
    // visible button whose action is a no-op.
    function testJumpToLatestResponseOnLoadUpdatesStickyControl() {
      const toggles = [];
      const { controller } = makeController({
        containerTarget: {
          scrollTop: 0,
          scrollHeight: 800,
          clientHeight: 200,
          getBoundingClientRect: () => ({ top: 0 })
        },
        messagesTarget: {
          querySelectorAll: () => [],
          append: () => {}
        },
        hasStickyJumpToLatestTarget: true,
        stickyJumpToLatestTarget: {
          classList: { toggle: (cls, cond) => toggles.push({ cls, cond }) }
        }
      });
      const origTurbo = globalThis.Turbo;

      try {
        globalThis.Turbo = { navigator: { currentVisit: { action: "advance" } } };
        controller.jumpToLatestResponseOnLoad();
      } finally {
        globalThis.Turbo = origTurbo;
      }

      const hidden = toggles.find((t) => t.cls === "opacity-0");
      if (!hidden || hidden.cond !== true) {
        throw new Error("Expected on-load fallback to hide sticky jump-to-latest at the bottom");
      }
    }

    // @spec CHAT-SCROLL-001 — Show the sticky jump-to-latest button when
    // the user has scrolled past the start of the last assistant response
    // (anchor's top is above the container's top — viewport-relative).
    function testHandleScrollShowsStickyJumpToLatestWhenAnchorAboveViewport() {
      const anchor = { getBoundingClientRect: () => ({ top: -50 }) };
      const toggles = [];
      const { controller } = makeController({
        containerTarget: {
          scrollTop: 800,
          scrollHeight: 2000,
          clientHeight: 400,
          getBoundingClientRect: () => ({ top: 0 })
        },
        messagesTarget: {
          querySelectorAll: () => [ anchor ],
          append: () => {}
        },
        hasStickyJumpToLatestTarget: true,
        stickyJumpToLatestTarget: {
          classList: { toggle: (cls, cond) => toggles.push({ cls, cond }) }
        }
      });

      controller.handleScroll();

      const visible = toggles.find((t) => t.cls === "opacity-100");
      if (!visible || visible.cond !== true) {
        throw new Error("Expected sticky jump-to-latest to become visible when the anchor is above the viewport top");
      }
    }

    // @spec CHAT-SCROLL-001 — Hide the sticky button when the anchor is in
    // view, so a click would be a no-op (a fixed pixel threshold would
    // show it even when there's nothing to jump to).
    function testHandleScrollHidesStickyJumpToLatestWhenAnchorInView() {
      const anchor = { getBoundingClientRect: () => ({ top: 200 }) };
      const toggles = [];
      const { controller } = makeController({
        containerTarget: {
          scrollTop: 100,
          scrollHeight: 2000,
          clientHeight: 400,
          getBoundingClientRect: () => ({ top: 0 })
        },
        messagesTarget: {
          querySelectorAll: () => [ anchor ],
          append: () => {}
        },
        hasStickyJumpToLatestTarget: true,
        stickyJumpToLatestTarget: {
          classList: { toggle: (cls, cond) => toggles.push({ cls, cond }) }
        }
      });

      controller.handleScroll();

      const hidden = toggles.find((t) => t.cls === "opacity-0");
      if (!hidden || hidden.cond !== true) {
        throw new Error("Expected sticky jump-to-latest to stay hidden when the anchor is already in view");
      }
    }

    // @spec CHAT-SCROLL-001 — Without an assistant anchor, the sticky
    // button uses the bottom-distance fallback (same rule the auto-scroll
    // uses), so it tracks "is the bottom visible?" rather than guessing a
    // pixel threshold.
    function testHandleScrollStickyJumpToLatestFallsBackToBottomDistance() {
      const toggles = [];
      const { controller } = makeController({
        containerTarget: { scrollTop: 0, scrollHeight: 1000, clientHeight: 200 },
        messagesTarget: {
          querySelectorAll: () => [],
          append: () => {}
        },
        hasStickyJumpToLatestTarget: true,
        stickyJumpToLatestTarget: {
          classList: { toggle: (cls, cond) => toggles.push({ cls, cond }) }
        }
      });

      controller.handleScroll();

      const visible = toggles.find((t) => t.cls === "opacity-100");
      if (!visible || visible.cond !== true) {
        throw new Error("Expected sticky jump-to-latest to be visible when the bottom is far away and no anchor exists");
      }
    }

    function testHandleScrollShowsBackToTopWhenScrolled() {
      const toggles = [];
      const { controller } = makeController({
        containerTarget: { scrollTop: 300, scrollHeight: 2000, clientHeight: 400 },
        hasBackToTopTarget: true,
        backToTopTarget: {
          classList: { toggle: (cls, cond) => toggles.push({ cls, cond }) }
        }
      });

      controller.handleScroll();

      const visible = toggles.find((t) => t.cls === "opacity-100");
      if (!visible || visible.cond !== true) {
        throw new Error("Expected back-to-top to become visible when scrollTop > 200");
      }

      const interactive = toggles.find((t) => t.cls === "pointer-events-auto");
      if (!interactive || interactive.cond !== true) {
        throw new Error("Expected back-to-top to become interactive when scrollTop > 200");
      }
    }

    function testHandleScrollHidesBackToTopAtTop() {
      const toggles = [];
      const { controller } = makeController({
        containerTarget: { scrollTop: 50, scrollHeight: 2000, clientHeight: 400 },
        hasBackToTopTarget: true,
        backToTopTarget: {
          classList: { toggle: (cls, cond) => toggles.push({ cls, cond }) }
        }
      });

      controller.handleScroll();

      const hidden = toggles.find((t) => t.cls === "opacity-0");
      if (!hidden || hidden.cond !== true) {
        throw new Error("Expected back-to-top to be hidden when scrollTop <= 200");
      }
    }

    function testUpdateViewportHeightTracksPanelOffset() {
      const styleWrites = [];
      const { controller } = makeController({
        element: {
          getBoundingClientRect: () => ({ top: 123.2 }),
          style: {
            setProperty: (name, value) => styleWrites.push({ name, value })
          }
        }
      });

      withScrollY(0, () => controller.updateViewportHeight());

      if (styleWrites.length !== 1) {
        throw new Error(`Expected 1 viewport height style write, got ${styleWrites.length}`);
      }
      if (styleWrites[0].name !== "--chat-panel-offset-top") {
        throw new Error(`Expected viewport offset variable write, got ${styleWrites[0].name}`);
      }
      if (styleWrites[0].value !== "124px") {
        throw new Error(`Expected viewport offset to round up to 124px, got ${styleWrites[0].value}`);
      }
    }

    function testUpdateViewportHeightClampsNegativeOffset() {
      const styleWrites = [];
      const { controller } = makeController({
        element: {
          getBoundingClientRect: () => ({ top: -20 }),
          style: {
            setProperty: (name, value) => styleWrites.push({ name, value })
          }
        }
      });

      withScrollY(0, () => controller.updateViewportHeight());

      if (styleWrites[0].value !== "0px") {
        throw new Error(`Expected negative viewport offset to clamp to 0px, got ${styleWrites[0].value}`);
      }
    }

    // A restoration visit can connect the controller while the page is already
    // scrolled. Measuring viewport-relative would then understate the offset
    // (here: 123 - 400, clamped to 0) and size the panel a whole viewport tall,
    // handing the scroll role back to the document.
    function testUpdateViewportHeightIsScrollInvariant() {
      const styleWrites = [];
      const { controller } = makeController({
        element: {
          getBoundingClientRect: () => ({ top: 123.2 - 400 }),
          style: {
            setProperty: (name, value) => styleWrites.push({ name, value })
          }
        }
      });

      withScrollY(400, () => controller.updateViewportHeight());

      if (styleWrites[0].value !== "124px") {
        throw new Error(`Expected scrolled page to measure the same 124px offset, got ${styleWrites[0].value}`);
      }
    }

    // The reopen CTA lives inside Workspace, which is nested in Session
    // details. Un-hiding it must unfold both disclosures or the recovery path
    // remains invisible.
    function testStoppedCapabilityUnfoldsItsDisclosureChain() {
      const attributes = [];
      const sessionDetails = { setAttribute: (name, value) => attributes.push({ target: "session", name, value }) };
      const details = {
        setAttribute: (name, value) => attributes.push({ target: "workspace", name, value }),
        parentElement: { closest: (selector) => (selector === "details" ? sessionDetails : null) }
      };
      const reopenForm = {
        classList: { contains: (cls) => cls === "hidden", toggle: () => {} },
        closest: (selector) => (selector === "[data-chat-workspace-disclosure]" ? details : null)
      };
      const { controller } = makeController({
        element: {
          querySelectorAll: (selector) => (
            selector === "[data-chat-capability-stopped-only]" ? [ reopenForm ] : []
          )
        }
      });

      controller.updateCapabilityActions("stopped");

      if (!attributes.some((attr) => attr.target === "workspace" && attr.name === "open") ||
          !attributes.some((attr) => attr.target === "session" && attr.name === "open")) {
        throw new Error("Expected a revealed stopped-only action to open its Workspace and Session details disclosures");
      }
    }

    // ...but a capability that hides the action must not yank the disclosure
    // open, or an unrelated capability broadcast would expand the header.
    function testHiddenCapabilityActionLeavesDisclosureAlone() {
      const attributes = [];
      const details = { setAttribute: (name, value) => attributes.push({ name, value }) };
      const cloneForm = {
        classList: { contains: () => false, toggle: () => {} },
        closest: (selector) => (selector === "[data-chat-workspace-disclosure]" ? details : null)
      };
      const { controller } = makeController({
        element: {
          querySelectorAll: (selector) => (
            selector === "[data-chat-capability-ready-only]" ? [ cloneForm ] : []
          )
        }
      });

      controller.updateCapabilityActions("stopped");

      if (attributes.length !== 0) {
        throw new Error("Expected a hidden ready-only action to leave its <details> untouched");
      }
    }

    // Snapshot broadcasts re-send the current capability. Reopening the
    // disclosure on every same-state payload would fight a user who
    // intentionally collapsed Workspace, so an action that was already visible
    // must leave its <details> disclosure untouched.
    function testSameStateBroadcastLeavesDisclosureAlone() {
      const attributes = [];
      const details = { setAttribute: (name, value) => attributes.push({ name, value }) };
      const alreadyVisibleForm = {
        classList: { contains: () => false, toggle: () => {} },
        closest: (selector) => (selector === "[data-chat-workspace-disclosure]" ? details : null)
      };
      const { controller } = makeController({
        element: {
          querySelectorAll: (selector) => (
            selector === "[data-chat-capability-stopped-only]" ? [ alreadyVisibleForm ] : []
          )
        }
      });

      controller.updateCapabilityActions("stopped");

      if (attributes.length !== 0) {
        throw new Error("Expected a same-state broadcast to leave the disclosure untouched when the action was already visible");
      }
    }

    function testChatSettingsAutosaveReportsResult() {
      const { controller } = makeController();
      const status = { textContent: "" };
      let submissions = 0;
      const form = {
        querySelector: () => status,
        requestSubmit: () => { submissions += 1; }
      };

      controller.saveSettings({ currentTarget: form });
      if (submissions !== 1 || status.textContent !== "Saving…") {
        throw new Error("Changing chat settings should submit and show progress");
      }

      controller.settingsSubmitted({ currentTarget: form, detail: { success: false } });
      if (status.textContent !== "Could not save chat settings") {
        throw new Error("Failed chat settings save should show an error");
      }

      controller.settingsSubmitted({ currentTarget: form, detail: { success: true } });
      if (status.textContent !== "Chat settings saved") {
        throw new Error("Successful chat settings save should show confirmation");
      }
    }

    // @spec CHAT-API-023 — A dropped connection mid-turn must not leave the
    // in-flight bubble stranded just because it already streamed text: the
    // server never persisted that text (no message_created ever arrived to
    // replace it), so it is stale and must be torn down on disconnect (#4225).
    function testDisconnectMidStreamRemovesOrphanedBubbleWithContent() {
      const wrapper = { removed: false, remove() { this.removed = true; } };
      const bubble = {
        dataset: { streamMessageId: "stream-1" },
        closest: (selector) => (selector === "div" ? wrapper : null)
      };
      const { controller } = makeController({
        streaming: true,
        currentStreamId: "stream-1",
        messagesTarget: {
          querySelector: (selector) => (selector === 'article[data-stream-message-id="stream-1"]' ? bubble : null),
          querySelectorAll: () => [],
          append: () => {}
        },
        toggleTyping: () => {},
        dispatchChatState: () => {},
        setStatus: () => {}
      });

      controller.handleDisconnected();

      if (!wrapper.removed) {
        throw new Error("Expected a disconnect mid-stream to remove the orphaned bubble even though it already streamed content");
      }
      if (controller.streaming) {
        throw new Error("Expected streaming to be reset to false after a disconnect");
      }
    }

    // Mirrors the disconnect case for a provider error mid-stream: handleError
    // must remove the bubble unconditionally, not just when it is still empty.
    function testErrorMidStreamRemovesOrphanedBubbleWithContent() {
      const wrapper = { removed: false, remove() { this.removed = true; } };
      const bubble = {
        dataset: { streamMessageId: "stream-1" },
        closest: (selector) => (selector === "div" ? wrapper : null)
      };
      const { controller } = makeController({
        currentStreamId: "stream-1",
        pendingContent: null,
        messagesTarget: {
          querySelector: (selector) => (selector === 'article[data-stream-message-id="stream-1"]' ? bubble : null),
          querySelectorAll: () => [],
          append: () => {}
        },
        setBusy: () => {},
        toggleTyping: () => {},
        setStatus: () => {}
      });

      controller.handleError({ message_id: "stream-1", message: "Provider unavailable" });

      if (!wrapper.removed) {
        throw new Error("Expected a provider error mid-stream to remove the orphaned bubble even though it already streamed content");
      }
    }

    // A write-tool confirmation pause is a terminal path too (the turn stops
    // to await approval) and must tear down any bubble that streamed
    // reasoning/narration text before the pause, same as message_complete
    // and error.
    function testToolConfirmationRemovesOrphanedBubbleWithContent() {
      const wrapper = { removed: false, remove() { this.removed = true; } };
      const bubble = {
        dataset: { streamMessageId: "stream-1" },
        closest: (selector) => (selector === "div" ? wrapper : null)
      };
      const { controller } = makeController({
        currentStreamId: "stream-1",
        messagesTarget: {
          querySelector: (selector) => (selector === 'article[data-stream-message-id="stream-1"]' ? bubble : null),
          querySelectorAll: () => [],
          append: () => {}
        },
        setBusy: () => {},
        toggleTyping: () => {},
        setStatus: () => {},
        scrollToBottom: () => {}
      });

      controller.handleMessageToolConfirmation({ stream_message_id: "stream-1", tool_name: "trigger_agent_run" });

      if (!wrapper.removed) {
        throw new Error("Expected a tool-confirmation pause to remove an orphaned bubble that streamed narration text");
      }
    }

    // @spec CHAT-SCROLL-001 @spec CHAT-API-023 — A non-persisted streaming bubble at the
    // transcript tail must never become the "Jump to latest" anchor: it can
    // vanish (error, disconnect) or get rewritten (final markdown render)
    // under the user. The anchor must fall back to the last persisted
    // assistant response instead (#4225).
    function testAnchorSelectionExcludesTrailingStreamingBubble() {
      const persistedAnchor = { dataset: {} };
      const streamingBubble = { dataset: { streamMessageId: "stream-1" } };
      const { controller } = makeController({
        messagesTarget: {
          querySelectorAll: (selector) => (
            selector.includes("[data-message-id]") ? [ persistedAnchor ] : [ persistedAnchor, streamingBubble ]
          ),
          append: () => {}
        }
      });

      const anchor = controller.lastAssistantTextResponse();

      if (anchor !== persistedAnchor) {
        throw new Error("Expected lastAssistantTextResponse to skip the trailing streaming bubble and return the persisted anchor");
      }
    }

    // @spec CHAT-SCROLL-001 @spec CHAT-API-023 — With no persisted assistant response yet (only
    // a live streaming bubble), the anchor must fall back to null rather than
    // ever returning the bubble.
    function testAnchorSelectionReturnsNullWithOnlyAStreamingBubble() {
      const { controller } = makeController({
        messagesTarget: {
          querySelectorAll: (selector) => (selector.includes("[data-message-id]") ? [] : [ { dataset: { streamMessageId: "stream-1" } } ]),
          append: () => {}
        }
      });

      const anchor = controller.lastAssistantTextResponse();

      if (anchor !== null) {
        throw new Error("Expected lastAssistantTextResponse to return null when only a streaming bubble exists");
      }
    }

    // @spec CHAT-API-023 — Reconnecting mid-turn must trigger a resync so any
    // broadcast lost during the gap (message_created / message_complete /
    // error) is recovered; a stable initial connect must not. ActionCable
    // always runs disconnected() before the reconnect's connected() fires, and
    // disconnected() already resets `streaming` to false — so this exercises
    // the real disconnect-then-reconnect sequence (not just handleConnected()
    // in isolation) to prove the "turn was in flight" signal survives that
    // reset instead of being read back as false.
    function testHandleConnectedTriggersResyncWhenResumingATurn() {
      let resyncCalls = 0;
      const { controller } = makeController({
        streaming: true,
        toggleTyping: () => {},
        dispatchChatState: () => {},
        setStatus: () => {},
        resyncTranscript: () => { resyncCalls += 1; }
      });

      controller.handleDisconnected();
      controller.handleConnected();

      if (resyncCalls !== 1) {
        throw new Error(`Expected handleConnected to resync exactly once when resuming a turn, got ${resyncCalls}`);
      }
    }

    function testHandleConnectedSkipsResyncOnStableConnection() {
      let resyncCalls = 0;
      const { controller } = makeController({
        streaming: false,
        setStatus: () => {},
        resyncTranscript: () => { resyncCalls += 1; }
      });

      controller.handleConnected();

      if (resyncCalls !== 0) {
        throw new Error(`Expected handleConnected not to resync on a stable initial connect, got ${resyncCalls} calls`);
      }
    }

    // @spec CHAT-API-023 — A disconnect that happens while no turn is in
    // flight (the common case: idle between turns, or the very first
    // connect) must not trigger a resync on the next reconnect, since there
    // is nothing lost to recover.
    function testHandleConnectedSkipsResyncAfterIdleDisconnect() {
      let resyncCalls = 0;
      const { controller } = makeController({
        streaming: false,
        setStatus: () => {},
        resyncTranscript: () => { resyncCalls += 1; }
      });

      controller.handleDisconnected();
      controller.handleConnected();

      if (resyncCalls !== 0) {
        throw new Error(`Expected handleConnected not to resync after an idle disconnect, got ${resyncCalls} calls`);
      }
    }

    function immediateThenable(value) {
      return {
        then(onFulfilled) {
          return immediateThenable(onFulfilled(value));
        },
        catch() {
          return this;
        }
      };
    }

    // @spec CHAT-API-023 — resyncTranscript fetches every page persisted
    // after the last message the client actually rendered, and replays each
    // one through the same handleMessageCreated path a live broadcast uses.
    function testResyncTranscriptReplaysMessagesSinceLastRenderedId() {
      const rendered = { dataset: { messageId: "42" } };
      const replayed = [];
      let fetchedSinceId = null;
      const { controller } = makeController({
        messagesTarget: {
          querySelectorAll: (selector) => (selector === "[data-message-id]" ? [ rendered ] : []),
          append: () => {}
        },
        scrollToBottom: () => {},
        fetchRecentMessages: (sinceId) => {
          fetchedSinceId = sinceId;
          return immediateThenable({
            messages: [ { message_id: 43, html: "<article></article>" } ],
            hasMore: false
          });
        },
        handleMessageCreated: (data) => { replayed.push(data); }
      });

      controller.resyncTranscript();

      if (fetchedSinceId !== 42) {
        throw new Error(`Expected resync to fetch messages since the last rendered id (42), got ${fetchedSinceId}`);
      }
      if (replayed.length !== 1 || replayed[0].message_id !== 43) {
        throw new Error(`Expected resync to replay the fetched message through handleMessageCreated, got ${JSON.stringify(replayed)}`);
      }
    }

    // @spec CHAT-API-023 — A reconnect may span more than one bounded server
    // page. Follow each returned cursor so the transcript converges without a
    // manual reload.
    function testResyncTranscriptReplaysEveryPage() {
      const rendered = { dataset: { messageId: "42" } };
      const fetchedCursors = [];
      const replayed = [];
      const pages = {
        42: { messages: [ { message_id: 43, html: "<article></article>" } ], hasMore: true },
        43: { messages: [ { message_id: 44, html: "<article></article>" } ], hasMore: false }
      };
      const { controller } = makeController({
        messagesTarget: {
          querySelectorAll: (selector) => (selector === "[data-message-id]" ? [ rendered ] : []),
          append: () => {}
        },
        scrollToBottom: () => {},
        fetchRecentMessages: (sinceId) => {
          fetchedCursors.push(sinceId);
          return immediateThenable(pages[sinceId]);
        },
        handleMessageCreated: (data) => { replayed.push(data.message_id); }
      });

      controller.resyncTranscript();

      if (JSON.stringify(fetchedCursors) !== JSON.stringify([ 42, 43 ])) {
        throw new Error(`Expected resync to fetch every page, got ${JSON.stringify(fetchedCursors)}`);
      }
      if (JSON.stringify(replayed) !== JSON.stringify([ 43, 44 ])) {
        throw new Error(`Expected resync to replay every page, got ${JSON.stringify(replayed)}`);
      }
    }

    // A gap covering the session's very first message leaves nothing
    // rendered to resync from. Must no-op rather than fetch the whole
    // history unbounded.
    function testResyncTranscriptNoOpsWithNothingRenderedYet() {
      let fetchCalls = 0;
      const { controller } = makeController({
        messagesTarget: {
          querySelectorAll: () => [],
          append: () => {}
        },
        fetchRecentMessages: () => {
          fetchCalls += 1;
          return immediateThenable({ messages: [], hasMore: false });
        }
      });

      controller.resyncTranscript();

      if (fetchCalls !== 0) {
        throw new Error("Expected resyncTranscript to no-op when nothing has been rendered yet");
      }
    }

    // @spec CHAT-API-023 — A mid-stream disconnect clears currentStreamId,
    // but the turn can still be in flight server-side: ProcessMessageJob only
    // broadcasts message_start once, so reconnecting resumes chunks for the
    // same stream id with nothing to re-arm tracking. ensureAssistantMessage
    // recreates the bubble either way, so a chunk for an untracked stream id
    // must re-arm currentStreamId/streaming — otherwise a later error/pause/
    // tool-only completion bails out of removePendingAssistantMessage and the
    // recreated bubble is orphaned (#4225).
    function testMessageChunkRearmsTrackingForAnUntrackedStream() {
      const bubble = { streamMessageId: "stream-1" };
      const { controller } = makeController({
        streaming: false,
        currentStreamId: null,
        expectedStreamSequence: 1,
        ignoredStreamIds: new Set(),
        scrollToBottom: () => {},
        ensureAssistantMessage: () => bubble
      });

      controller.handleMessageChunk({ message_id: "stream-1", sequence: 1, content: "partial" });

      if (controller.currentStreamId !== "stream-1") {
        throw new Error(`Expected currentStreamId to re-arm to 'stream-1', got '${controller.currentStreamId}'`);
      }
      if (!controller.streaming) {
        throw new Error("Expected streaming to re-arm to true for an untracked chunk");
      }
    }

    // @spec CHAT-API-023 — A malformed broadcast without a stream id cannot
    // belong to an in-flight assistant turn, so it must not create an
    // `undefined` transient bubble at the transcript tail.
    function testMessageChunkWithoutStreamIdIsIgnored() {
      const { controller } = makeController({
        streaming: false,
        currentStreamId: null,
        expectedStreamSequence: 1,
        ignoredStreamIds: new Set(),
        ensureAssistantMessage: () => {
          throw new Error("Expected a chunk without a stream id not to render a bubble");
        }
      });

      controller.handleMessageChunk({ sequence: 1, content: "partial" });

      if (controller.currentStreamId !== null || controller.streaming) {
        throw new Error("Expected a chunk without a stream id to leave stream tracking idle");
      }
    }

    // The ordinary path (message_start already armed tracking) must not be
    // disturbed by this guard — a chunk for the already-tracked stream is a
    // no-op on currentStreamId/streaming.
    function testMessageChunkForTheTrackedStreamLeavesTrackingUnchanged() {
      let streamingWrites = 0;
      const bubble = { streamMessageId: "stream-1" };
      const { controller } = makeController({
        currentStreamId: "stream-1",
        expectedStreamSequence: 1,
        ignoredStreamIds: new Set(),
        scrollToBottom: () => {},
        ensureAssistantMessage: () => bubble
      });
      Object.defineProperty(controller, "streaming", {
        get() { return true; },
        set() { streamingWrites += 1; }
      });

      controller.handleMessageChunk({ message_id: "stream-1", sequence: 1, content: "more" });

      if (controller.currentStreamId !== "stream-1") {
        throw new Error(`Expected currentStreamId to remain 'stream-1', got '${controller.currentStreamId}'`);
      }
      if (streamingWrites !== 0) {
        throw new Error(`Expected no redundant write to streaming for an already-tracked stream, got ${streamingWrites}`);
      }
    }

    // @spec CHAT-API-023 — After reconnecting, a user can start stream B while
    // stream A still emits server-side. Late A events must not take ownership
    // from B or terminate B's in-flight UI.
    function testLateStreamEventsDoNotReplaceOrTerminateTheActiveStream() {
      const appendedContent = [];
      let removedBubbles = 0;
      const removedStreamBubbles = [];
      const { controller } = makeController({
        currentStreamId: "stream-a",
        ensureAssistantMessage: () => {
          throw new Error("Expected a late chunk for stream A not to render a bubble");
        },
        removePendingAssistantMessage: () => { removedBubbles += 1; },
        removeStreamingMessage: (streamId) => { removedStreamBubbles.push(streamId); },
        resyncTranscript: () => {},
        scrollToBottom: () => {},
        toggleTyping: () => {},
        dispatchChatState: () => {},
        setBusy: () => {},
        incrementTokenUsage: () => {}
      });

      controller.handleDisconnected();
      controller.handleConnected();
      controller.handleMessageStart({ message_id: "stream-b", model: "assistant" });
      controller.handleMessageChunk({ message_id: "stream-a", sequence: 1, content: "late A" });
      controller.handleMessageComplete({ message_id: "stream-a" });

      if (controller.currentStreamId !== "stream-b" || !controller.streaming) {
        throw new Error("Expected late stream A events to leave stream B active");
      }
      if (removedBubbles !== 2) {
        throw new Error(`Expected disconnect and stream B startup cleanup, got ${removedBubbles}`);
      }
      if (removedStreamBubbles.join(",") !== "stream-a") {
        throw new Error(`Expected only stale stream A cleanup, got ${removedStreamBubbles.join(",")}`);
      }

      controller.ensureAssistantMessage = () => ({});
      controller.messageControllerFor = () => ({ appendContent: (content) => appendedContent.push(content) });
      controller.handleMessageChunk({ message_id: "stream-b", sequence: 1, content: "B continues" });
      controller.handleMessageComplete({ message_id: "stream-b" });

      if (appendedContent.join("") !== "B continues") {
        throw new Error(`Expected stream B to keep receiving chunks, got ${appendedContent.join("")}`);
      }
      if (controller.currentStreamId !== null || controller.streaming) {
        throw new Error("Expected stream B's matching completion to release the streaming state");
      }
      if (removedStreamBubbles.join(",") !== "stream-a,stream-b") {
        throw new Error(`Expected both stream cleanups, got ${removedStreamBubbles.join(",")}`);
      }
    }

    function testLastRenderedMessageIdReturnsHighestId() {
      const { controller } = makeController({
        messagesTarget: {
          querySelectorAll: (selector) => (selector === "[data-message-id]" ? [
            { dataset: { messageId: "10" } },
            { dataset: { messageId: "37" } },
            { dataset: { messageId: "22" } }
          ] : []),
          append: () => {}
        }
      });

      const id = controller.lastRenderedMessageId();

      if (id !== 37) {
        throw new Error(`Expected the highest rendered message id (37), got ${id}`);
      }
    }

    // @spec CHAT-API-025
    function testSameOriginNavigationHandsTheSessionToThePopup() {
      const { controller } = makeController();
      const events = [];
      const navigations = [];
      const localStorage = new Map();
      const originalWindow = globalThis.window;

      globalThis.window = {
        location: {
          href: "https://paid.test/chat/42",
          origin: "https://paid.test",
          assign(url) { navigations.push(url); }
        },
        CustomEvent: class {
          constructor(type, options) {
            this.type = type;
            this.detail = options.detail;
          }
        },
        dispatchEvent(event) { events.push(event); },
        localStorage: {
          getItem(key) { return localStorage.get(key) || null; },
          setItem(key, value) { localStorage.set(key, value); }
        }
      };

      controller.accountIdValue = 7;
      controller.hasAccountIdValue = true;
      controller.sessionIdValue = 42;
      const event = {
        button: 0,
        target: {
          closest(selector) {
            if (selector !== "[data-chat-navigate-url], a[href]") throw new Error(`Unexpected selector: ${selector}`);
            return { dataset: { chatNavigateUrl: "/settings/api_keys#provider-api-keys" } };
          }
        },
        preventDefault() { this.prevented = true; }
      };

      try {
        controller.navigate(event);

        const historyEvent = {
          button: 0,
          target: {
            closest() {
              return { dataset: { chatToolHistoryMore: "true" }, getAttribute() { return "/chat/42/tool_history"; } };
            }
          },
          preventDefault() { throw new Error("Tool-history navigation must remain with its Turbo frame"); }
        };
        controller.navigate(historyEvent);

        const malformedEvent = {
          button: 0,
          target: {
            closest() {
              return { dataset: { chatNavigateUrl: "http://[" } };
            }
          }
        };
        if (controller.navigationUrl(malformedEvent) !== null) {
          throw new Error("Expected malformed navigation URLs to be ignored");
        }
      } finally {
        globalThis.window = originalWindow;
      }

      if (!event.prevented) throw new Error("Expected chat navigation to prevent Turbo from replacing the chat surface");
      if (events.length !== 1 || events[0].type !== "chat:navigate" || events[0].detail.sessionId !== 42) {
        throw new Error(`Expected chat navigation to hand session 42 to the popup, saw ${JSON.stringify(events)}`);
      }
      const handoff = JSON.parse(localStorage.get("paid:chat-popup:7"));
      if (!handoff.open || !handoff.followNavigation || handoff.sessionId !== 42) {
        throw new Error(`Expected chat navigation to persist a one-page popup handoff, saw ${JSON.stringify(handoff)}`);
      }
      if (navigations.join(",") !== "https://paid.test/settings/api_keys#provider-api-keys") {
        throw new Error(`Expected fragment-preserving full-page navigation, saw ${JSON.stringify(navigations)}`);
      }

    }

    function run() {
      testChatSettingsAutosaveReportsResult();
      testToolCallAppendsCardAndUpdatesStatus();
      testProgressRemainsVisibleThroughToolResultsAndClearsOnFailure();
      testSubscriptionRestoresActiveTurnProgress();
      testToolCallWithUnknownToolName();
      testToolCallWithMissingHtmlDoesNotAppend();
      testToolResultAppendsCard();
      testToolResultWithMissingHtmlDoesNotAppend();
      testConsecutiveLiveToolCardsShareCollapsedGroupAndFallbackRemovesIt();
      testReplayedToolCardsUseTheGroupingPath();
      testResolvedToolCardMergesIntoPrecedingGroup();
      testResolvedToolCardMergesWithPrecedingSingleCard();
      testMessageCompleteResetsStreamingState();
      testMessageCompleteRemovesStreamingBubble();
      testMessageCompleteReleasesFallbackWithoutActiveStreamId();
      testMessageChunksRequireContiguousSequence();
      testSendMessageTracksPendingContentForRestoration();
      testCustomFirstMessageHidesStarterQuestions();
      withWindowEvent(testStarterQuestionSubmitsOnceAndReturnsAfterFailure);
      testStarterQuestionTransportFailureKeepsRetryAffordance();
      testStarterQuestionAfterSubscriptionRejectionKeepsRetryAffordance();
      testSendMessageReportsDeliveryOnEvent();
      testHandleErrorRestoresPendingContentIntoInput();
      testHandleErrorPreservesNewComposerDraft();
      testHandleErrorNoOpsWithoutPendingContent();
      testHandleErrorDoesNotRestoreWithoutRetryable();
      testHandleErrorRestoresRetryAffordanceForChannelRejection();
      testHandleErrorKeepsQuestionsHiddenAfterUserTurn();
      testMessageCompleteClearsPendingContent();
      testToolConfirmationClearsPendingContent();
      testToolEventsDoNotResetStreamingBeforeComplete();
      testHandleEventDispatchesToolCall();
      testOnboardingRetryRedirectsToTheApiKeyForm();
      testFallbackNoticeRemovesStaleToolCards();
      testFallbackNoticeKeepsStreamActiveForReplacementChunks();
      testRegularMessageCreatedKeepsAttemptToolCards();
      testCapabilityChangedUpdatesPanelIconAndActions();
      testSystemNoticeReplacementTargetsTopLevelElement();
      testSystemNoticeDeletionTargetsTopLevelElement();
      testSmoothScrollToAnimatesContainer();
      testSmoothScrollToNoOpForZeroDistance();
      testSmoothScrollToJumpsInstantlyWhenReducedMotionPreferred();
      testScrollToInputScrollsToBottom();
      testScrollToTopScrollsToZero();
      testScrollToLatestResponseSmoothScrollsToAnchor();
      testLastAssistantTextResponseExcludesStreamingBubbles();
      testScrollToLatestResponseFallsBackToBottom();
      testJumpToLatestResponseOnLoadSetsScrollTopInstantly();
      testConnectDefersInitialJumpUntilAfterChildControllersRender();
      testDisconnectRemembersTranscriptScrollPosition();
      testJumpToLatestResponseOnLoadRestoresTranscriptPosition();
      testJumpToLatestResponseOnLoadFallsBackWhenTranscriptPositionIsMissing();
      testJumpToLatestResponseOnLoadFallsBackToBottom();
      testJumpToLatestResponseOnLoadUpdatesStickyControl();
      testHandleScrollShowsBackToTopWhenScrolled();
      testHandleScrollHidesBackToTopAtTop();
      testHandleScrollShowsStickyJumpToLatestWhenAnchorAboveViewport();
      testHandleScrollHidesStickyJumpToLatestWhenAnchorInView();
      testHandleScrollStickyJumpToLatestFallsBackToBottomDistance();
      testUpdateViewportHeightTracksPanelOffset();
      testUpdateViewportHeightClampsNegativeOffset();
      testUpdateViewportHeightIsScrollInvariant();
      testStoppedCapabilityUnfoldsItsDisclosureChain();
      testHiddenCapabilityActionLeavesDisclosureAlone();
      testSameStateBroadcastLeavesDisclosureAlone();
      testDisconnectMidStreamRemovesOrphanedBubbleWithContent();
      testErrorMidStreamRemovesOrphanedBubbleWithContent();
      testToolConfirmationRemovesOrphanedBubbleWithContent();
      testAnchorSelectionExcludesTrailingStreamingBubble();
      testAnchorSelectionReturnsNullWithOnlyAStreamingBubble();
      testHandleConnectedTriggersResyncWhenResumingATurn();
      testHandleConnectedSkipsResyncOnStableConnection();
      testHandleConnectedSkipsResyncAfterIdleDisconnect();
      testResyncTranscriptReplaysMessagesSinceLastRenderedId();
      testResyncTranscriptReplaysEveryPage();
      testResyncTranscriptNoOpsWithNothingRenderedYet();
      testMessageChunkRearmsTrackingForAnUntrackedStream();
      testMessageChunkWithoutStreamIdIsIgnored();
      testMessageChunkForTheTrackedStreamLeavesTrackingUnchanged();
      testLateStreamEventsDoNotReplaceOrTerminateTheActiveStream();
      testLastRenderedMessageIdReturnsHighestId();
      testSameOriginNavigationHandsTheSessionToThePopup();
    }

    try {
      run();
    } catch (error) {
      console.error(error.message || error);
      process.exit(1);
    }
  JAVASCRIPT

  def self.run
    Open3.capture3("node", "-e", SCRIPT, chdir: Rails.root.to_s)
  end
end

RSpec.describe ChatControllerNodeHarness, :no_db do
  it "keeps chat tool streaming and live capability UI updates consistent" do
    stdout, stderr, status = described_class.run

    expect(status.success?).to be(true), <<~MESSAGE
      Node regression harness failed.
      stdout:
      #{stdout}
      stderr:
      #{stderr}
    MESSAGE
  end
end
