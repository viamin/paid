# frozen_string_literal: true

module ChatSessions
  # Resolves a pending write-tool confirmation (RDR-028). On approval the tool is
  # dispatched with +confirmed: true+ (Pundit re-checked at execution time), the
  # result is persisted, and the agent loop resumes. On denial a structured
  # +{ status: "denied" }+ result is fed back so the model can adjust. Both
  # outcomes persist, so the confirmation survives reconnects and idle-reaper
  # boundaries.
  #
  # When several write tools are pending at once (a multi-tool batch), each is
  # resolved independently; the agent loop only resumes once the *last* pending
  # confirmation is settled, so the rebuilt conversation never exposes an
  # unanswered tool call to the model.
  class ResolveToolCall
    include ToolDispatch
    include FallbackLoop

    class ResolutionConflictError < ArgumentError; end

    DECISIONS = %i[approve deny].freeze
    DENIED_RESULT = { status: "denied", message: "The requested action was not approved" }.freeze

    attr_reader :chat_session, :actor, :tool_call_message, :decision, :llm_client,
      :on_tool_call_resolved, :stream_message_id,
      :transport_attempt_message

    def initialize(chat_session:, actor: chat_session.created_by, tool_call_message:, decision:, llm_client: nil, on_chunk: nil,
      on_message_persisted: nil, on_tool_call_resolved: nil, stream_message_id: nil)
      @chat_session = chat_session
      @actor = actor
      @tool_call_message = tool_call_message
      @decision = decision.to_sym
      @llm_client = llm_client
      @on_chunk = on_chunk
      @on_message_persisted_callback = on_message_persisted
      @on_tool_call_resolved = on_tool_call_resolved
      @stream_message_id = stream_message_id
      @transport_attempt_message = originating_user_message
    end

    def self.call(...)
      new(...).call
    end

    def call
      # @spec CHAT-API-004
      # @spec API-CONVERSATION-DELEGATION-004
      validate_decision!
      prepare_resolution!
      on_tool_call_resolved&.call(tool_call_message)

      result = if post_dispatch_confirmation?
        resolve_post_dispatch_confirmation!
      else
        resume_loop_unless_other_pending if resolve_pending_tool_call!
      end
      chat_turn&.complete!(result) if result
      result
    rescue StandardError, NotImplementedError => e
      chat_turn&.fail!(error: e)
      raise
    end

    # See ChatSessions::SendMessage#on_message_persisted: same checkpoint
    # tracking, keyed off the turn that originally paused for this
    # confirmation (#4680).
    def on_message_persisted
      @turn_tracking_callback ||= lambda do |message, **kwargs|
        chat_turn&.record_activity!(message)
        @on_message_persisted_callback&.call(message, **kwargs)
      end
    end

    # @spec CHAT-TURN-RECOVERY-002
    def on_chunk
      @heartbeat_callback ||= chat_turn&.heartbeat_callback(@on_chunk)
    end

    private

    def chat_turn
      return nil unless transport_attempt_message

      @chat_turn ||= ChatTurn.find_by(user_message_id: transport_attempt_message.id)
    end

    # Keep the initial turn's user row for transport attempt accounting. A
    # confirmation can be resolved while a newer turn is being sent, so using
    # the session's current last user message would misattribute this request.
    # @spec API-CONVERSATION-DELEGATION-002
    def originating_user_message
      chat_session.messages.where(role: "user").where("id < ?", tool_call_message.id).order(id: :desc).first
    end

    # @spec QUESTION-EXPLORATION-001
    def prepare_resolution!
      chat_session.with_lock do
        validate_session_state!
        claim_resolution!
        ChatSessions::Resume.call(chat_session: chat_session) if chat_session.closed? && chat_session.inline_only?
        update_session_activity
      end
    end

    def validate_decision!
      raise ArgumentError, "decision must be approve or deny" unless DECISIONS.include?(decision)
    end

    def validate_session_state!
      raise ArgumentError, "Chat session is archived." if chat_session.archived?
      # @spec QUESTION-EXPLORATION-001
      # Closed workspace transcripts stay read-only until ChatSessions::Reopen
      # restores the workspace: close already tore down the container an
      # approved tool would dispatch against.
      raise ArgumentError, "workspace chat sessions cannot be resumed" if chat_session.closed_workspace_session?
    end

    # Atomically transition this tool call from +pending+ to its decision status
    # via a database compare-and-swap, so only one concurrent resolver wins a
    # race (double-click, two browser tabs, channel + HTTP endpoint). The claim
    # happens *before* the tool is dispatched, so the losing caller raises
    # before producing any side effects — a write tool can never run twice for a
    # single request.
    def claim_resolution!
      # @spec CHAT-API-004
      rows = chat_session.messages
        .where(id: tool_call_message.id, tool_status: "pending")
        .update_all(tool_status: decision_status)

      raise ResolutionConflictError, "Tool call is not awaiting confirmation" if rows.zero?

      tool_call_message.reload
    end

    def resolve_pending_tool_call!
      if destination_repository_changed?
        return resolve_missing_destination! unless destination_project

        refresh_destination_confirmation!(destination_project.full_name)
        return false
      end

      return approve_tool_call! if approve?

      deny_tool_call!
      true
    end

    # @spec CHAT-TOOL-CONFIRMATION-006
    def destination_repository_changed?
      return false unless approve? && tool_call_message.tool_name == "create_issue"

      destination_project&.full_name != tool_call_message.metadata["destination_repository"]
    end

    def refresh_destination_confirmation!(repository)
      metadata = tool_call_message.metadata.merge(
        "destination_project_id" => destination_project_id,
        "destination_repository" => repository
      )
      tool_call_message.update!(tool_status: "pending", metadata:)
      on_tool_call_resolved&.call(tool_call_message)
      log_destination_reconfirmation(repository)
    end

    def resolve_missing_destination!
      persist_tool_result(
        status: "error",
        error: "invalid_arguments",
        message: "create_issue requires a project_id from this account"
      )
      true
    end

    def log_destination_reconfirmation(repository)
      Rails.logger.warn(
        message: "chat_tool_confirmation.destination_reconfirmed",
        chat_session_id: chat_session.id,
        tool_name: tool_call_message.tool_name,
        destination_repository: repository
      )
    end

    def destination_project
      @destination_project ||= Project.where(account: chat_session.account)
        .find_by(id: destination_project_id)
    end

    def destination_project_id
      tool_call_message.metadata["destination_project_id"] || tool_call_message.tool_arguments["project_id"]
    end

    # Post-dispatch tools run their mutating second phase (e.g. activating or
    # discarding a draft Change Intent Record) during confirmation resolution.
    # `claim_resolution!` has already flipped the row out of `pending` by the
    # time this runs, so a failed second phase must roll the status back to
    # `pending` — otherwise the draft is stranded behind an approved/denied row
    # that this service (which only accepts pending rows) can never touch again.
    # The rolled-back confirmation is re-broadcast so the human can retry it.
    def resolve_post_dispatch_confirmation!
      result = resolve_post_dispatch_confirmation
      return rollback_to_pending(error_result: result) if error_result?(result)

      persist_tool_result(result)
      resume_loop_unless_other_pending
    end

    def approve_tool_call!
      result = dispatch_tool(name: tool_call_message.tool_name, arguments: confirmed_arguments)
      return refresh_destination_after_dispatch!(result) if destination_changed_result?(result)

      persist_tool_result(result)
      true
    end

    def deny_tool_call!
      persist_tool_result(DENIED_RESULT)
      true
    end

    def destination_changed_result?(result)
      result.is_a?(Hash) && (result[:error] || result["error"]) == "destination_changed"
    end

    def refresh_destination_after_dispatch!(result)
      @destination_project = nil
      refresh_destination_confirmation!(result[:repository] || result["repository"])
      false
    end

    def rollback_to_pending(error_result:)
      chat_session.messages
        .where(id: tool_call_message.id, tool_status: decision_status)
        .update_all(tool_status: "pending")
      tool_call_message.reload
      on_tool_call_resolved&.call(tool_call_message)
      log_rolled_back_confirmation(error_result:)
    end

    def error_result?(result)
      return false unless result.is_a?(Hash)

      result[:status] == "error" || result["status"] == "error"
    end

    def log_rolled_back_confirmation(error_result:)
      Rails.logger.warn(
        message: "chat_tool_confirmation.rolled_back",
        chat_session_id: chat_session.id,
        tool_name: tool_call_message.tool_name,
        tool_error: error_result[:error] || error_result["error"],
        error_message: error_result[:message] || error_result["message"]
      )
    end

    def decision_status
      approve? ? "approved" : "denied"
    end

    def approve?
      decision == :approve
    end

    def post_dispatch_confirmation?
      Tools::Registry.post_dispatch_confirmation?(tool_call_message.tool_name)
    end

    # The model never sees the +confirmed+ flag (it is stripped from advertised
    # schemas). Approval injects it here so the write tool's guard passes — the
    # human approver, not the model, authorizes the mutation.
    def confirmed_arguments
      # @spec CHAT-API-004
      arguments = (tool_call_message.tool_arguments || {}).merge("confirmed" => true)
      return arguments unless tool_call_message.tool_name == "create_issue"

      arguments.merge("confirmed_repository" => tool_call_message.metadata["destination_repository"])
    end

    def resolve_post_dispatch_confirmation
      resolve_tool_confirmation(
        name: tool_call_message.tool_name,
        decision: decision,
        pending_result: tool_call_message.tool_result || {}
      )
    end

    def persist_tool_result(result)
      message = chat_session.messages.create!(
        role: "tool",
        content: result.to_json,
        tool_result: result,
        tool_call_id: tool_call_message.tool_call_id,
        tool_name: tool_call_message.tool_name
      )

      ChatDiagrams::AttachToMessage.call(message: message)
      on_message_persisted&.call(message)
      message
    end

    def resume_loop_unless_other_pending
      return nil if other_pending_confirmations?

      run_with_fallbacks
    end

    def other_pending_confirmations?
      chat_session.messages.pending_tool_confirmations.exists?
    end

    def update_session_activity
      chat_session.update!(
        idle_timeout_at: ChatSession::IDLE_TIMEOUT_DURATION.from_now
      )
    end
  end
end
