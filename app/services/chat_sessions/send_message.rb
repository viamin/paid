# frozen_string_literal: true

module ChatSessions
  # Core message exchange: persists the user message, then runs the agent loop
  # via `ChatSessions::AgentLoop`, streaming response chunks and persisting the
  # assistant response (including tool call/result messages). Write tools pause
  # the loop for human confirmation (RDR-028); see `ChatSessions::ResolveToolCall`.
  #
  # @example
  #   ChatSessions::SendMessage.call(
  #     chat_session: session,
  #     content: "How do I fix this bug?",
  #     on_chunk: ->(chunk) { ActionCable.server.broadcast(channel, chunk) }
  #   )
  class SendMessage
    include FallbackLoop

    # Raised by the pre-persist guards (content and session-state validation),
    # which run before `persist_user_message`, so no user turn was rendered yet.
    # Distinguishing these from an ArgumentError raised later in the turn (e.g.
    # one re-raised by AgentLoop after the user message was already broadcast)
    # lets the job flag only these as retryable (@spec ONBOARD-CHAT-017).
    # Subclasses ArgumentError so existing callers that rescue ArgumentError
    # (controllers, API) keep their current behavior.
    class PrePersistRejection < ArgumentError; end

    attr_reader :chat_session, :actor, :content, :llm_client, :stream_message_id,
      :transport_attempt_message, :chat_turn

    MAX_CONTENT_LENGTH = 12_000

    def initialize(chat_session:, actor: chat_session.created_by, content:, on_chunk: nil, on_message_persisted: nil, llm_client: nil, stream_message_id: nil)
      @chat_session = chat_session
      @actor = actor
      @content = content
      @on_chunk = on_chunk
      @on_message_persisted_callback = on_message_persisted
      @llm_client = llm_client
      @stream_message_id = stream_message_id
    end

    def self.call(...)
      new(...).call
    end

    def call
      # @spec CHAT-API-002
      # @spec CHAT-API-005
      validate_content!
      validate_session_state!
      check_token_limit!
      resume_session_if_needed!

      persist_user_message
      # @spec CHAT-TURN-RECOVERY-001
      @chat_turn = ChatTurn.start!(chat_session: chat_session, user_message: transport_attempt_message)
      unless chat_turn.claim_initial_attempt!
        raise ChatTurn::RecoveryRequiredError, "This turn already has durable activity and requires recovery."
      end

      persist_pending_confirmation_notice # @spec PARTIAL-CLOSEOUT-017
      assistant_message = run_with_fallbacks
      chat_turn.complete!(assistant_message) if assistant_message
      update_session_activity
      assistant_message
    rescue ChatTurn::RecoveryRequiredError
      raise
    rescue StandardError, NotImplementedError => e
      chat_turn&.fail!(error: e)
      raise
    end

    # Wraps the caller-supplied callback so every message AgentLoop/FallbackLoop
    # persists during the turn also bumps the durable checkpoint tracked by
    # ChatTurn (#4680) — last_activity_at, and whether a write tool has been
    # dispatched (which gates automatic recovery eligibility).
    def on_message_persisted
      @turn_tracking_callback ||= lambda do |message, **kwargs|
        chat_turn&.record_activity!(message)
        @on_message_persisted_callback&.call(message, **kwargs)
      end
    end

    # @spec CHAT-TURN-RECOVERY-001 @spec CHAT-TURN-RECOVERY-002
    def on_chunk
      @heartbeat_callback ||= chat_turn&.heartbeat_callback(@on_chunk)
    end

    private

    def resume_session_if_needed!
      return unless chat_session.status == "closed"

      ChatSessions::Resume.call(chat_session: chat_session)
    end

    def validate_content!
      raise PrePersistRejection, "content cannot be blank" if content.blank?
      raise PrePersistRejection, "content exceeds maximum length of #{MAX_CONTENT_LENGTH} characters" if content.length > MAX_CONTENT_LENGTH
    end

    def validate_session_state!
      raise PrePersistRejection, "Chat session is archived." if chat_session.status == "archived"
      return if chat_session.status == "active"
      return if resumable_closed_session?
      raise PrePersistRejection, "workspace chat sessions cannot be resumed" if chat_session.closed_workspace_session?

      raise PrePersistRejection, "chat session must be active"
    end

    def resumable_closed_session?
      chat_session.status == "closed" && chat_session.inline_only?
    end

    # @spec CHAT-API-014
    def check_token_limit!
      # Usage accounting is an authoritative guard, so it must not become
      # permissive when a worker starts without (or loses) its tenant GUC.
      # The query remains bounded to this already-resolved chat session.
      result = TenantContext.with_system_access do
        ChatSessions::CheckTokenLimit.call(chat_session: chat_session)
      end
      # Capture the baseline so AgentLoop can guard mid-loop without re-running
      # the same SUM aggregation (see AgentLoop#token_budget).
      @token_budget = result[:remaining_tokens]
      return if result[:within_limit]

      persist_token_limit_error(result)

      raise TokenLimitExceededError.new(
        "Chat token limit reached (#{result[:limit_type]}): #{result[:limit]} tokens",
        remaining: 0,
        limit: result[:limit],
        limit_type: result[:limit_type],
        used: result[:used_tokens]
      )
    end

    # Persists a durable, visible explanation of the rejection (#3847) so it
    # survives reload instead of living only in a transient status string.
    # The user's own message is intentionally NOT persisted here — the send
    # was rejected before any work was attempted.
    def persist_token_limit_error(result)
      built = TokenLimitErrorMessage.build(
        limit_type: result[:limit_type],
        limit: result[:limit],
        used: result[:used_tokens]
      )
      message = chat_session.messages.create!(role: "system", content: built.content, metadata: built.metadata)
      on_message_persisted&.call(message)
      message
    end

    def persist_user_message
      @transport_attempt_message = existing_user_message || create_user_message

      chat_session.generate_title_from_content!
      on_message_persisted&.call(transport_attempt_message)
      transport_attempt_message
    end

    # A restarted job retains its stream id. Reusing the original user row
    # lets its already-persisted tool results remain in the reconstructed
    # transcript instead of turning recovery into another tool dispatch.
    def existing_user_message
      return unless stream_message_id

      chat_session.messages.find_by(role: "user", metadata: { "stream_message_id" => stream_message_id })
    end

    def create_user_message
      chat_session.messages.create!(
        role: "user",
        content: content,
        metadata: { "stream_message_id" => stream_message_id }.compact
      )
    end

    # A conversational reply (e.g. "yes") is not a confirmation. When a write
    # tool still awaits explicit approval, persist a durable notice stating
    # that this message is not an approval, naming the pending action(s), and
    # confirming nothing has run yet — then let the loop continue over it.
    # The notice is a system row, so the model also sees it and cannot mistake
    # the reply for execution. Deterministic by construction: the pending row
    # is only ever settled through ChatSessions::ResolveToolCall.
    # @spec PARTIAL-CLOSEOUT-017
    def persist_pending_confirmation_notice
      pending = chat_session.messages.pending_tool_confirmations.order(:id).to_a
      return if pending.empty?

      tool_names = pending.map { |message| message.tool_name.presence || "tool" }.uniq
      message = chat_session.messages.create!(
        role: "system",
        content: pending_confirmation_notice_content(tool_names),
        metadata: {
          "pending_confirmation_notice" => true,
          "tool_names" => tool_names,
          "pending_message_ids" => pending.map(&:id)
        }
      )
      on_message_persisted&.call(message)
      message
    end

    def pending_confirmation_notice_content(tool_names)
      list = tool_names.map { |name| "`#{name}`" }.join(", ")
      "This message was not treated as approval. #{tool_names.size == 1 ? "One action" : "#{tool_names.size} actions"} " \
        "(#{list}) still await confirmation in this conversation. " \
        "Use the Approve / Deny buttons on the awaiting-confirmation card to execute or refuse it. " \
        "No action has run yet."
    end

    def update_session_activity
      chat_session.update!(
        idle_timeout_at: ChatSession::IDLE_TIMEOUT_DURATION.from_now
      )
    end

    # Reuse the pre-loop budget baseline so the mid-loop guard does not issue a
    # second SUM query per turn. Only forward when a limit is configured; a nil
    # baseline means "unlimited" and AgentLoop re-derives nil cheaply.
    def extra_agent_loop_kwargs
      @token_budget ? { token_budget: @token_budget } : {}
    end
  end
end
