# frozen_string_literal: true

class ChatSessions::ProcessMessageJob < ApplicationJob
queue_as :within_5_seconds

  discard_on ActiveRecord::RecordNotFound do |job, error|
    chat_session_id = job.arguments.first&.dig(:chat_session_id)
    stream_message_id = job.arguments.first&.dig(:stream_message_id)
    job.send(:broadcast_error, chat_session_id, stream_message_id, "Session no longer exists") if chat_session_id
  end

  def perform(chat_session_id:, content:, stream_message_id:, actor_id: nil)
    # @spec CHAT-API-002, CHAT-API-014, CHAT-API-022
    chat_session = ChatSession.find(chat_session_id)
    actor = chat_session.account.users.find(actor_id || chat_session.created_by_id)
    stream_name = "chat_session:#{chat_session.id}"

    chunk_sequence = 0

    assistant_message = ChatSessions::SendMessage.call(
      chat_session: chat_session,
      actor: actor,
      content: content,
      stream_message_id: stream_message_id,
      on_message_persisted: ->(message, stream_message_id: nil) {
        broadcast_persisted_message(stream_name, message, stream_message_id: stream_message_id)
      },
      on_chunk: ->(chunk) {
        chunk_sequence += 1
        ActionCable.server.broadcast(stream_name, {
          type: "message_chunk",
          message_id: stream_message_id,
          content: chunk,
          sequence: chunk_sequence
        })
      }
    )

    ActionCable.server.broadcast(stream_name, {
      type: "message_complete",
      message_id: stream_message_id,
      tokens: {
        input: assistant_message&.tokens_input,
        output: assistant_message&.tokens_output
      }
    })
  rescue ChatSessions::SendMessage::PrePersistRejection => e
    # Content/session-state validation runs before persist_user_message, so no
    # user turn was rendered: retryable, so the client restores the composer
    # draft and onboarding starter questions (@spec ONBOARD-CHAT-017).
    broadcast_error(chat_session_id, stream_message_id, e.message, retryable: true)
  rescue ArgumentError => e
    # An ArgumentError that is not a pre-persist rejection reaches here only
    # after persist_user_message already broadcast (and rendered) the user's
    # message — e.g. AgentLoop#invoke_llm_client re-raising a non-arity
    # ArgumentError. It is NOT retryable: re-showing the starter questions and
    # restoring the composer draft would duplicate the already-rendered turn on
    # resend (@spec ONBOARD-CHAT-017).
    broadcast_error(chat_session_id, stream_message_id, e.message)
  rescue NotImplementedError => e
    broadcast_error(chat_session_id, stream_message_id, e.message)
  rescue ChatSessions::LlmClientConfigurationError => e
    broadcast_error(chat_session_id, stream_message_id, e.message)
  rescue ChatTurn::RecoveryRequiredError => e
    classify_interrupted_turn!(chat_session:, stream_message_id:) if executions > 1
    broadcast_error(chat_session_id, stream_message_id, e.message)
  rescue ChatSessions::TokenLimitExceededError => e # @spec CHAT-API-014
    # check_token_limit! rejects before persist_user_message, so this send was
    # never rendered as a turn: retryable (@spec ONBOARD-CHAT-017).
    broadcast_error(chat_session_id, stream_message_id, e.message,
      limit_type: e.limit_type, limit: e.limit, used: e.used, retryable: true)
  rescue AgentHarness::RateLimitError => e
    # @spec CHAT-API-017
    Rails.logger.warn(
      message: "chat_process_message_job.rate_limited",
      chat_session_id: chat_session_id,
      error_class: e.class.name,
      error: e.message
    )
    pause_message = ChatSessions::MarkRateLimited.call(chat_session: chat_session, error: e)
    broadcast_persisted_message(stream_name, pause_message)
    broadcast_error(chat_session_id, stream_message_id, ChatSessions::ErrorMessage.for(e))
  rescue AgentHarness::Error => e
    Rails.logger.error(
      message: "chat_process_message_job.provider_error",
      chat_session_id: chat_session_id,
      error_class: e.class.name,
      error: e.message
    )
    broadcast_error(chat_session_id, stream_message_id, ChatSessions::ErrorMessage.for(e))
  rescue ActiveRecord::RecordNotFound
    raise
  rescue StandardError => e
    Rails.logger.error(
      message: "chat_process_message_job.failed",
      chat_session_id: chat_session_id,
      error_class: e.class.name,
      error: e.message
    )
    broadcast_error(chat_session_id, stream_message_id, "An unexpected error occurred")
  end

  private

  # @spec CHAT-TURN-RECOVERY-004
  def classify_interrupted_turn!(chat_session:, stream_message_id:)
    user_message = chat_session.messages.find_by(
      role: "user",
      metadata: { "stream_message_id" => stream_message_id }
    )
    ChatTurn.active.find_by(user_message_id: user_message&.id)&.classify_replay_safe_infrastructure_failure!
  end

  def broadcast_persisted_message(stream_name, message, stream_message_id: nil)
    # @spec CHAT-API-002
    event_type = if message.role == "tool"
      "message_tool_result"
    elsif message.role == "assistant" && message.tool_name.present? && message.content.nil?
      message.pending_confirmation? ? "message_tool_confirmation" : "message_tool_call"
    else
      "message_created"
    end

    ActionCable.server.broadcast(stream_name, {
      type: event_type,
      message_id: message.id,
      role: message.role,
      tool_name: message.tool_name,
      tool_call_id: message.tool_call_id,
      tool_arguments: message.tool_arguments,
      tool_result: message.tool_result,
      fallback_notice: message.fallback_notice?,
      stream_message_id: stream_message_id,
      html: ApplicationController.render(
        partial: "chat_messages/message",
        locals: { message: message }
      )
    })
  end

  def broadcast_error(chat_session_id, stream_message_id, error_message, **extra)
    stream_name = "chat_session:#{chat_session_id}"
    ActionCable.server.broadcast(stream_name, {
      type: "error",
      message_id: stream_message_id,
      message: error_message
    }.merge(extra.compact))
  end

  def tenant_account
    TenantContext.with_system_access do
      payload = arguments.first
      chat_session_id = payload&.dig(:chat_session_id) || payload&.dig("chat_session_id")
      ChatSession.find_by(id: chat_session_id)&.account
    end
  end
end
