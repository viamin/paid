# frozen_string_literal: true

require "rails_helper"

RSpec.describe ChatSessions::ProcessMessageJob, type: :job do
  # @spec CHAT-API-002
  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, account: account) }
  let(:chat_session) { create(:chat_session, account: account, created_by: user) }
  let(:stream_message_id) { SecureRandom.uuid }
  let(:stream_name) { "chat_session:#{chat_session.id}" }

  let(:llm_client) { instance_double(ChatSessions::BuildLlmClient::HttpClient) }

  before do
    allow(ChatSessions::BuildLlmClient).to receive(:call).and_return(llm_client)
  end

  # @spec CHAT-TURN-RECOVERY-004
  it "classifies an unfinished turn when the same job is executed again" do
    user_message = create(:chat_message, chat_session: chat_session, role: "user",
      metadata: { "stream_message_id" => stream_message_id })
    turn = create(:chat_turn, status: "streaming", chat_session: chat_session, user_message: user_message)
    job = described_class.new(chat_session_id: chat_session.id, content: "Hello",
      stream_message_id: stream_message_id)
    job.executions = 1

    job.perform_now

    expect(turn.reload.metadata).to include("recovery_classification" => "infrastructure_failure")
  end

  it "does not classify an overlapping first execution as an infrastructure failure" do
    user_message = create(:chat_message, chat_session: chat_session, role: "user",
      metadata: { "stream_message_id" => stream_message_id })
    turn = create(:chat_turn, status: "streaming", chat_session: chat_session, user_message: user_message)

    described_class.perform_now(chat_session_id: chat_session.id, content: "Hello",
      stream_message_id: stream_message_id)

    expect(turn.reload.metadata).not_to include("recovery_classification")
  end

  it "does not classify a completed turn when an old job is executed again" do
    user_message = create(:chat_message, chat_session: chat_session, role: "user",
      metadata: { "stream_message_id" => stream_message_id })
    turn = create(:chat_turn, status: "completed", chat_session: chat_session,
      user_message: user_message, completed_at: Time.current)
    job = described_class.new(chat_session_id: chat_session.id, content: "Hello",
      stream_message_id: stream_message_id)
    job.executions = 1

    job.perform_now

    expect(turn.reload.metadata).not_to include("recovery_classification")
  end

  it "does not rebroadcast message_start while processing the turn" do
    assistant_msg = create(:chat_message, :assistant, chat_session: chat_session,
      tokens_input: 20, tokens_output: 10)

    allow(ChatSessions::SendMessage).to receive(:call).and_return(assistant_msg)

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Hello",
        stream_message_id: stream_message_id
      )
    }.not_to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_start", message_id: stream_message_id))
  end

  it "calls SendMessage and broadcasts message_complete with aggregate tokens" do
    assistant_msg = create(:chat_message, :assistant, chat_session: chat_session,
      tokens_input: 20, tokens_output: 10)

    allow(ChatSessions::SendMessage).to receive(:call).and_return(assistant_msg)

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Hello",
        stream_message_id: stream_message_id
      )
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(
        type: "message_complete",
        message_id: stream_message_id,
        tokens: { input: 20, output: 10 }
      ))
  end

  # @spec QUESTION-EXPLORATION-007
  it "passes the requesting collaborator to SendMessage" do
    collaborator = create(:user, account: account)
    allow(ChatSessions::SendMessage).to receive(:call).and_return(nil)

    described_class.perform_now(
      chat_session_id: chat_session.id,
      actor_id: collaborator.id,
      content: "Hello",
      stream_message_id: stream_message_id
    )

    expect(ChatSessions::SendMessage).to have_received(:call).with(
      hash_including(actor: collaborator, chat_session: chat_session)
    )
  end

  it "broadcasts message_complete with nil tokens when a write tool pauses" do
    # @spec CHAT-API-003 @spec CHAT-API-023
    pending_msg = create(:chat_message, chat_session: chat_session,
      role: "assistant", content: nil,
      tool_name: "trigger_agent_run", tool_call_id: "call_pause",
      tool_arguments: { "project_id" => 1 }, tool_status: "pending")

    allow(ChatSessions::SendMessage).to receive(:call) do |**kwargs|
      kwargs[:on_message_persisted]&.call(pending_msg, stream_message_id: stream_message_id)
      nil
    end

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Run it",
        stream_message_id: stream_message_id
      )
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_tool_confirmation", tool_name: "trigger_agent_run", stream_message_id: stream_message_id))
      .and have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_complete", message_id: stream_message_id,
        tokens: { input: nil, output: nil }))
  end

  it "does not broadcast an error when a write tool pauses" do
    # @spec CHAT-API-003
    pending_msg = create(:chat_message, chat_session: chat_session,
      role: "assistant", content: nil,
      tool_name: "trigger_agent_run", tool_call_id: "call_pause",
      tool_arguments: { "project_id" => 1 }, tool_status: "pending")

    allow(ChatSessions::SendMessage).to receive(:call) do |**kwargs|
      kwargs[:on_message_persisted]&.call(pending_msg)
      nil
    end

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Run it",
        stream_message_id: stream_message_id
      )
    }.not_to have_broadcasted_to(stream_name).with(hash_including(type: "error"))
  end

  it "broadcasts message_tool_call for assistant messages with a tool name and nil content" do
    tool_call_msg = create(:chat_message, chat_session: chat_session,
      role: "assistant", content: nil,
      tool_name: "list_projects", tool_call_id: "call_123", tool_arguments: { "query" => "all" })
    assistant_msg = create(:chat_message, :assistant, chat_session: chat_session, tokens_input: 5, tokens_output: 3)
    allow(ChatSessions::SendMessage).to receive(:call) do |**kwargs|
      kwargs[:on_message_persisted]&.call(tool_call_msg)
      assistant_msg
    end

    expect {
      described_class.perform_now(chat_session_id: chat_session.id, content: "Use a tool",
        stream_message_id: stream_message_id)
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_tool_call", tool_name: "list_projects",
        tool_call_id: "call_123", tool_arguments: { "query" => "all" }))
  end

  it "broadcasts message_tool_result for tool-role messages" do
    tool_result_msg = create(:chat_message, chat_session: chat_session,
      role: "tool", content: '{"projects":[]}',
      tool_name: "list_projects", tool_call_id: "call_123", tool_result: { "projects" => [] })
    assistant_msg = create(:chat_message, :assistant, chat_session: chat_session, tokens_input: 5, tokens_output: 3)
    allow(ChatSessions::SendMessage).to receive(:call) do |**kwargs|
      kwargs[:on_message_persisted]&.call(tool_result_msg)
      assistant_msg
    end

    expect {
      described_class.perform_now(chat_session_id: chat_session.id, content: "Use a tool",
        stream_message_id: stream_message_id)
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_tool_result", tool_name: "list_projects",
        tool_call_id: "call_123", tool_result: { "projects" => [] }))
  end

  it "broadcasts message_created for regular user and assistant messages" do
    user_msg = create(:chat_message, chat_session: chat_session, role: "user", content: "Hello")
    assistant_msg = create(:chat_message, :assistant, chat_session: chat_session,
      tokens_input: 10, tokens_output: 5)

    allow(ChatSessions::SendMessage).to receive(:call) do |**kwargs|
      kwargs[:on_message_persisted]&.call(user_msg)
      kwargs[:on_message_persisted]&.call(assistant_msg, stream_message_id: stream_message_id)
      assistant_msg
    end

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Hello",
        stream_message_id: stream_message_id
      )
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_created", role: "user"))
      .and have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_created", role: "assistant"))
  end

  it "broadcasts message_complete even when a tool call fails" do
    tool_result_msg = create(:chat_message, chat_session: chat_session,
      role: "tool", content: '{"status":"error"}',
      tool_name: "list_projects", tool_call_id: "call_err",
      tool_result: { "status" => "error" })

    assistant_msg = create(:chat_message, :assistant, chat_session: chat_session,
      tokens_input: 5, tokens_output: 3)

    allow(ChatSessions::SendMessage).to receive(:call) do |**kwargs|
      kwargs[:on_message_persisted]&.call(tool_result_msg)
      assistant_msg
    end

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Run tool",
        stream_message_id: stream_message_id
      )
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_tool_result"))
      .and have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_complete"))
  end

  it "broadcasts a retryable error for pre-persist rejections" do
    # @spec ONBOARD-CHAT-017 — content/session-state validation runs before the
    # user message is persisted, so the client may restore the retry affordance.
    allow(ChatSessions::SendMessage).to receive(:call)
      .and_raise(ChatSessions::SendMessage::PrePersistRejection, "chat session must be active")

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Hello",
        stream_message_id: stream_message_id
      )
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "error", message: "chat session must be active", retryable: true))
  end

  it "broadcasts a non-retryable error for an ArgumentError raised after persist" do
    # @spec ONBOARD-CHAT-017 — an ArgumentError re-raised from the agent loop
    # arrives after the user message was already broadcast/rendered, so it must
    # not carry `retryable`; restoring the composer would duplicate the turn.
    allow(ChatSessions::SendMessage).to receive(:call)
      .and_raise(ArgumentError, "unexpected provider argument")

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Hello",
        stream_message_id: stream_message_id
      )
    }.to have_broadcasted_to(stream_name)
      .with(satisfy { |payload|
        payload[:type] == "error" &&
          payload[:message] == "unexpected provider argument" &&
          !payload.key?(:retryable)
      })
  end

  it "broadcasts error for token limit exceeded" do
    allow(ChatSessions::SendMessage).to receive(:call)
      .and_raise(ChatSessions::TokenLimitExceededError.new("limit reached", remaining: 0, limit: 100, limit_type: "session", used: 110))

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Hello",
        stream_message_id: stream_message_id
      )
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "error", message: "limit reached", limit_type: "session", limit: 100, used: 110, retryable: true))
  end

  it "broadcasts the persisted token-limit rejection as message_created alongside the error event" do
    # @spec CHAT-API-014
    configure_exhausted_token_limit

    expect(ChatSessions::CheckTokenLimit.call(chat_session: chat_session)).to include(
      within_limit: false,
      limit: 100,
      used_tokens: 110
    )

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Hello",
        stream_message_id: stream_message_id
      )
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_created", role: "system"))
      .and have_broadcasted_to(stream_name)
      .with(hash_including(type: "error", limit_type: "session", limit: 100, used: 110))

    expect(chat_session.messages.where(role: "user", content: "Hello")).not_to exist
  end

  it "broadcasts provider rate limit errors" do
    allow(ChatSessions::SendMessage).to receive(:call)
      .and_raise(AgentHarness::RateLimitError, "API rate limit exceeded: Weekly/Monthly Limit Exhausted")

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Hello",
        stream_message_id: stream_message_id
      )
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "error", message: "API rate limit exceeded: Weekly/Monthly Limit Exhausted"))
  end

  it "pauses the session and persists a durable pause notice when every runner is rate limited" do
    # @spec CHAT-API-017
    error = AgentHarness::RateLimitError.new("API rate limit exceeded", reset_time: 10.minutes.from_now)
    allow(ChatSessions::SendMessage).to receive(:call).and_raise(error)

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Hello",
        stream_message_id: stream_message_id
      )
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_created", role: "system"))

    expect(chat_session.reload).to be_rate_limited
    expect(chat_session.messages.where(role: "system").last).to be_rate_limit_paused
  end

  # @spec API-CONVERSATION-DELEGATION-003
  it "broadcasts a fallback notice and continues when a fallback runner is configured" do
    fallback_runner = configure_chat_fallback
    allow(ChatSessions::BuildLlmClient).to receive_messages(
      call: rate_limited_llm_client,
      for_fallback: successful_fallback_llm_client
    )

    expect {
      perform_message
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_created", role: "assistant",
        fallback_notice: true,
        html: include("Switching to #{fallback_runner.display_name} and continuing.")))
      .and have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_created", role: "assistant",
        html: include("Fallback answer")))
      .and have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_complete", tokens: { input: 10, output: 5 }))
  end

  it "continues on a runner selected while the rate-limited attempt is running" do
    # @spec CHAT-API-006
    fallback_runner = configure_chat_fallback(configured: false)
    fallback_runner.update!(enabled_for_fallback: false)
    stub_mid_attempt_runner_switch(fallback_runner)

    expect {
      perform_message
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_created", role: "assistant",
        fallback_notice: true,
        html: include("Switching to #{fallback_runner.display_name} and continuing.")))
      .and have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_created", role: "assistant",
        html: include("Fallback answer")))
  end

  it "broadcasts generic error for unexpected failures" do
    allow(ChatSessions::SendMessage).to receive(:call)
      .and_raise(StandardError, "provider timeout")

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "Hello",
        stream_message_id: stream_message_id
      )
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "error", message: "An unexpected error occurred"))
  end

  # @spec CHAT-TURN-RECOVERY-008
  it "persists and broadcasts a visible failure notice after a turn fails" do
    allow(ChatSessions::BuildLlmClient).to receive(:call).and_return(llm_client)
    allow(llm_client).to receive(:call).and_raise(StandardError, "transport accounting failed")

    expect {
      described_class.perform_now(chat_session_id: chat_session.id, content: "Hello",
        stream_message_id: stream_message_id)
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_created", role: "system", html: include("could not finish")))

    expect(chat_session.chat_turns.last.reload.status).to eq("failed")
    expect(chat_session.messages.last.metadata).to include("chat_turn_failure_notice" => true)
  end

  # @spec CHAT-API-002 CHAT-TURN-RECOVERY-008
  it "records an empty provider result as a retryable failed turn without an assistant answer" do
    allow(llm_client).to receive(:call).and_return(
      { content: nil, tool_calls: [], tokens_input: 12, tokens_output: 0, model: "model" }
    )

    expect {
      described_class.perform_now(chat_session_id: chat_session.id, content: "Hello",
        stream_message_id: stream_message_id)
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_created", role: "system", html: include("Retry")))

    turn = chat_session.chat_turns.last.reload
    expect(turn).to have_attributes(status: "failed", failure_classification: "empty_response")
    expect(chat_session.messages.where(role: "assistant")).to be_empty
    expect(chat_session.messages.last.metadata).to include(
      "chat_turn_failure_notice" => true,
      "retry_available" => true
    )
  end

  # @spec CHAT-TURN-RECOVERY-008
  it "keeps a provider failure visible after a page reload" do
    allow(llm_client).to receive(:call).and_raise(AgentHarness::Error, "runner unavailable")

    described_class.perform_now(chat_session_id: chat_session.id, content: "Hello",
      stream_message_id: stream_message_id)

    notice = chat_session.messages.order(id: :desc).first
    expect(notice).to be_chat_turn_failure_notice
    expect(notice.content).to include("could not finish")
  end

  # Exercises the REAL SendMessage service (not mocked) through the job with a
  # streaming LLM client, asserting the complete broadcast contract a
  # ChatChannel subscriber depends on to render a reply. This is the path the
  # chat UI uses; the per-example mocks above stub SendMessage entirely and so
  # cannot detect a regression in the streaming/broadcast wiring.
  it "broadcasts the full streaming sequence with chunk content and rendered html" do
    allow(ChatSessions::BuildLlmClient).to receive(:call).and_return(streaming_llm_client)

    expect {
      described_class.perform_now(
        chat_session_id: chat_session.id,
        content: "hi",
        stream_message_id: stream_message_id
      )
    }.to have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_chunk", message_id: stream_message_id, content: "Hello ", sequence: 1))
      .and have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_chunk", message_id: stream_message_id, content: "there!", sequence: 2))
      .and have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_created", role: "assistant",
        stream_message_id: stream_message_id, html: include("Hello there!")))
      .and have_broadcasted_to(stream_name)
      .with(hash_including(type: "message_complete", message_id: stream_message_id,
        tokens: { input: 10, output: 5 }))
  end

  it "broadcasts error and discards on missing session" do
    expect {
      described_class.perform_now(
        chat_session_id: -1,
        content: "Hello",
        stream_message_id: stream_message_id
      )
    }.not_to raise_error
  end

  def rate_limited_llm_client
    Class.new do
      def call(*)
        raise AgentHarness::RateLimitError, "API rate limit exceeded"
      end
    end.new
  end

  def configure_exhausted_token_limit
    create(:tenant_setting, account:, chat_settings: { "chat_session_token_limit" => 100 })
    chat_session.token_usages.create!(
      request_type: "chat_message", input_tokens: 80, output_tokens: 30,
      cost_cents: 1, llm_model: "test-model"
    )
  end

  # A streaming client that emits two chunks then returns a final assistant
  # response, exercising the real AgentLoop chunk path through the job.
  def streaming_llm_client
    Class.new do
      def call(_conversation, on_chunk: nil)
        on_chunk&.call("Hello ")
        on_chunk&.call("there!")
        { content: "Hello there!", tool_calls: [], tokens_input: 10, tokens_output: 5, model: "gpt-4o" }
      end
    end.new
  end

  def successful_fallback_llm_client
    instance_double(Proc, call: {
      content: "Fallback answer",
      tool_calls: [],
      tokens_input: 10,
      tokens_output: 5,
      model: "claude"
    })
  end

  def perform_message(content: "Hello")
    described_class.perform_now(
      chat_session_id: chat_session.id,
      content: content,
      stream_message_id: stream_message_id
    )
  end

  def stub_mid_attempt_runner_switch(fallback_runner)
    allow(ChatSessions::BuildLlmClient).to receive(:call)
      .with(hash_including(chat_session: chat_session, actor: user, message: be_a(ChatMessage)))
      .and_wrap_original do |_method, chat_session:, **|
        ChatSession.where(id: chat_session.id).update_all(runner_id: fallback_runner.id)
        rate_limited_llm_client
      end
    allow(ChatSessions::BuildLlmClient).to receive(:for_fallback)
      .with(hash_including(chat_session: chat_session, actor: user, message: be_a(ChatMessage)))
      .and_return(successful_fallback_llm_client)
  end

  def configure_chat_fallback(configured: true)
    ChatFallbackCatalog.seed_low_tier_models
    primary_runner = create(:runner, :api_key, user: user, runner_key: "opencode",
      provider_api_key: create(:provider_api_key, user: user, api_service_type: "openrouter"),
      config: { "opencode" => { "api_provider" => "openrouter", "model" => "moonshotai/kimi-k2" } })
    fallback_runner = create(:runner, :api_key, user: user, runner_key: "claude",
      provider_api_key: create(:provider_api_key, user: user, api_service_type: "anthropic"))

    user.settings.update!(kb_chat_fallback_runners: [ "claude" ]) if configured
    chat_session.update!(runner: primary_runner)
    fallback_runner
  end
end
