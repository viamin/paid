# frozen_string_literal: true

require "rails_helper"

RSpec.describe ChatChannel do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:chat_session) { create(:chat_session, account: account, created_by: user) }

  before do
    stub_connection current_user: user
  end

  describe "#subscribed" do
    it "subscribes to the chat session stream" do
      subscribe(session_id: chat_session.id)
      expect(subscription).to be_confirmed
      expect(subscription).to have_stream_from("chat_session:#{chat_session.id}")
    end

    it "transmits the current capability snapshot immediately after subscribing" do
      chat_session.update!(
        container_capability: "ready",
        container_ready_at: Time.current
      )

      subscribe(session_id: chat_session.id)

      expect(transmissions.find { |event| event["type"] == "capability_changed" }).to include(
        "type" => "capability_changed",
        "container_capability" => "ready",
        "container_capability_label" => "Workspace ready"
      )
    end

    # @spec CHAT-TURN-RECOVERY-009
    it "sends the latest durable turn status without a channel tenant context" do
      message = create(:chat_message, chat_session: chat_session, role: "user")
      create(:chat_turn, chat_session: chat_session, user_message: message, status: "streaming")
      create(:chat_message, chat_session: chat_session, role: "assistant", content: nil,
        tool_name: "list_projects", tool_call_id: "call_1", tool_arguments: {}, tool_status: "pending")

      TenantContext.clear!
      subscribe(session_id: chat_session.id)

      expect(transmissions.last).to include("type" => "turn_status", "status" => "streaming",
        "awaiting_confirmation" => true)
    end

    it "rejects subscription for non-existent session" do
      subscribe(session_id: -1)
      expect(subscription).to be_rejected
    end

    it "rejects subscription for another account's session" do
      other_account = create(:account)
      other_session = create(:chat_session, account: other_account)

      subscribe(session_id: other_session.id)
      expect(subscription).to be_rejected
    end

    # @spec QUESTION-EXPLORATION-007
    it "rejects subscription to a linked chat without project membership" do
      create(:user, account: account)
      member = create(:user, :member, account: account)
      project = create(:project, account: account)
      linked_session = create(:chat_session, account: account, project: project,
        clarifying_question_issue: create(:issue, project: project))

      stub_connection current_user: member
      subscribe(session_id: linked_session.id)

      expect(subscription).to be_rejected
    end

    # @spec QUESTION-EXPLORATION-019
    it "rejects subscription to a feature conversation without project access" do
      create(:user, account: account)
      member = create(:user, :member, account: account)
      project = create(:project, account: account)
      feature_session = create(:chat_session, account: account, project: project,
        feature_intent: create(:feature_intent, project: project))

      stub_connection current_user: member
      subscribe(session_id: feature_session.id)

      expect(subscription).to be_rejected
    end

    # @spec QUESTION-EXPLORATION-019
    it "confirms subscription to a feature conversation for a project collaborator" do
      collaborator = create(:user, :viewer, account: account)
      project = create(:project, account: account)
      collaborator.add_role(:project_viewer, project)
      feature_session = create(:chat_session, account: account, project: project,
        feature_intent: create(:feature_intent, project: project))

      stub_connection current_user: collaborator
      subscribe(session_id: feature_session.id)

      expect(subscription).to be_confirmed
      expect(subscription).to have_stream_from("chat_session:#{feature_session.id}")
    end
  end

  # @spec CHAT-SESSION-REOPEN-005
  # The browser opens a ChatChannel subscription over this stream and the
  # Stimulus `capability_changed` handler updates the header indicator from it.
  # Pinning the exact stream name the subscriber listens on against the stream
  # the production broadcaster targets is what proves the broadcast-driven
  # update path is wired end-to-end — a rename in either place breaks here, the
  # thing a reload-based system spec cannot catch.
  describe "capability broadcast delivery" do
    it "delivers capability_changed on the stream the ChatChannel subscribes to" do
      session = create(:chat_session, account:, created_by: user, container_capability: "pending")

      subscribe(session_id: session.id)
      expect(subscription).to be_confirmed
      expect(subscription).to have_stream_from("chat_session:#{session.id}")

      expect {
        session.update!(container_capability: "ready", container_ready_at: Time.current)
      }.to have_broadcasted_to("chat_session:#{session.id}")
        .with(hash_including(type: "capability_changed", container_capability: "ready", container_capability_label: "Workspace ready"))
    end

    it "broadcasts the capability snapshot when the clone manifest changes" do
      project = create(:project, account:)
      session = create(:chat_session, account:, created_by: user)

      subscribe(session_id: session.id)

      expect {
        session.append_clone_manifest_entry(
          project_id: project.id,
          project_name: project.name,
          project_full_name: project.full_name,
          cloned_at: Time.current,
          path: "/workspace/#{project.full_name.tr('/', '-')}",
          token_identity: "project-token:#{project.github_token.name}",
          status: "ready",
          stale: false
        )
        session.save!
      }.to have_broadcasted_to("chat_session:#{session.id}")
        .with(hash_including(type: "capability_changed"))
    end
  end

  describe "#send_message" do
    before do
      subscribe(session_id: chat_session.id)
    end

    it "broadcasts message_start and enqueues the job" do
      # @spec CHAT-API-002
      expect(ChatSessions::ProcessMessageJob).to receive(:perform_later).with(
        hash_including(chat_session_id: chat_session.id, actor_id: user.id, content: "Hello")
      )

      expect {
        perform :send_message, content: "Hello"
      }.to have_broadcasted_to("chat_session:#{chat_session.id}")
        .with(hash_including(type: "message_start"))
    end

    it "ignores blank content" do
      expect(ChatSessions::ProcessMessageJob).not_to receive(:perform_later)
      perform :send_message, content: ""
    end

    it "rejects users who cannot create chat messages" do
      viewer = create(:user, :viewer, account: account)

      stub_connection current_user: viewer
      subscribe(session_id: chat_session.id)

      expect(ChatSessions::ProcessMessageJob).not_to receive(:perform_later)

      expect {
        perform :send_message, content: "Hello"
      }.not_to have_broadcasted_to("chat_session:#{chat_session.id}")

      # @spec ONBOARD-CHAT-017 — the guard rejects before the job persists the
      # user message, so the client restores its retry affordance.
      expect(transmissions.last).to include("type" => "error",
        "message" => "You are not authorized to send messages", "retryable" => true)
    end

    it "enforces the per-user per-session rate limit" do
      allow(ChatMessages::RateLimit).to receive(:exceeded?).and_return(true)

      expect(ChatSessions::ProcessMessageJob).not_to receive(:perform_later)

      expect {
        perform :send_message, content: "Hello"
      }.not_to have_broadcasted_to("chat_session:#{chat_session.id}")

      # @spec ONBOARD-CHAT-017
      expect(transmissions.last).to include("type" => "error",
        "message" => "Rate limit exceeded", "retryable" => true)
    end

    it "rejects content exceeding maximum length" do
      long_content = "x" * (ChatSessions::SendMessage::MAX_CONTENT_LENGTH + 1)

      expect(ChatSessions::ProcessMessageJob).not_to receive(:perform_later)

      perform :send_message, content: long_content

      # @spec ONBOARD-CHAT-017
      expect(transmissions.last).to include("type" => "error",
        "message" => "Message exceeds maximum length", "retryable" => true)
    end
  end

  describe "#recover_stalled_turn" do
    let(:chat_turn) { create(:chat_turn, :stalled, chat_session: chat_session) }

    before do
      subscribe(session_id: chat_session.id)
    end

    # @spec CHAT-TURN-RECOVERY-005 @spec CHAT-TURN-RECOVERY-006
    it "claims recovery and enqueues the recovery job" do
      expect(ChatTurns::RecoverStalledTurnJob).to receive(:perform_later).with(
        hash_including(chat_turn_id: chat_turn.id, actor_id: user.id, triggered_by: "manual")
      )

      perform :recover_stalled_turn, chat_turn_id: chat_turn.id

      expect(chat_turn.reload.status).to eq("streaming")
    end

    it "rejects a second concurrent recovery request for the same turn" do
      chat_turn.claim_recovery!(triggered_by: "automatic")

      expect(ChatTurns::RecoverStalledTurnJob).not_to receive(:perform_later)

      perform :recover_stalled_turn, chat_turn_id: chat_turn.id

      expect(transmissions.last).to include("type" => "error", "message" => "This turn is already being recovered")
    end

    # @spec CHAT-TURN-RECOVERY-008
    it "retries an empty-response failure only once under double submission" do
      chat_turn.update!(status: "failed", failure_classification: "empty_response")
      allow(ChatTurns::RecoverStalledTurnJob).to receive(:perform_later)

      perform :recover_stalled_turn, chat_turn_id: chat_turn.id
      perform :recover_stalled_turn, chat_turn_id: chat_turn.id

      expect(ChatTurns::RecoverStalledTurnJob).to have_received(:perform_later).once
      expect(chat_turn.reload.status).to eq("streaming")
    end

    it "rejects users who cannot send chat messages" do
      viewer = create(:user, :viewer, account: account)
      stub_connection current_user: viewer
      subscribe(session_id: chat_session.id)

      expect(ChatTurns::RecoverStalledTurnJob).not_to receive(:perform_later)

      perform :recover_stalled_turn, chat_turn_id: chat_turn.id

      expect(transmissions.last).to include("type" => "error", "message" => "You are not authorized to resume this conversation")
    end

    it "errors when the turn does not exist" do
      expect(ChatTurns::RecoverStalledTurnJob).not_to receive(:perform_later)

      perform :recover_stalled_turn, chat_turn_id: -1

      expect(transmissions.last).to include("type" => "error", "message" => "Stalled turn not found")
    end
  end
end
