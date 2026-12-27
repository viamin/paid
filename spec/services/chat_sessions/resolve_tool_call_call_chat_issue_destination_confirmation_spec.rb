# frozen_string_literal: true

require "rails_helper"

RSpec.describe ChatSessions::ResolveToolCall, "#call" do
  let(:account) { create(:account) }
  let(:user) { create(:user, :member, account:) }
  let(:current_project) { create(:project, account:, owner: "paid", repo: "paid") }
  let(:destination_project) { create(:project, account:, owner: "viamin", repo: "crystalball") }
  let(:later_current_project) { create(:project, account:, owner: "other", repo: "application") }
  let(:chat_session) { create(:chat_session, account:, created_by: user, project: current_project) }
  let(:github_client) { instance_double(GithubClient) }
  let(:created_issue) { Struct.new(:number, :html_url).new(42, "https://github.com/viamin/crystalball/issues/42") }
  let(:initial_response) do
    {
      content: "I will file this for Crystalball.",
      tool_calls: [
        { id: "create-crystalball-issue", name: "create_issue", arguments: { "project_id" => destination_project.id, "title" => "Clarify settings" } }
      ],
      tokens_input: 40,
      tokens_output: 15,
      model: "gpt-4o"
    }
  end
  let(:llm_client) do
    Class.new do
      def initialize(responses)
        @responses = responses
        @index = 0
      end

      def call(_conversation, tools: nil)
        response = @responses.fetch(@index)
        @index += 1
        response
      end
    end.new([ initial_response, { content: "Filed.", tool_calls: [], tokens_input: 4, tokens_output: 2, model: "gpt-4o" } ])
  end

  before do
    create(:chat_session_project, chat_session:, project: destination_project, context_type: "reference")
    allow(Tools::Registry).to receive(:chat_definitions_for).with(user:, session: anything).and_return([])
    allow(GithubClient).to receive(:new).and_return(github_client)
    allow(github_client).to receive(:create_issue).and_return(created_issue)
    allow(Issues::UpsertFromGithub).to receive(:call).and_return(create(:issue, project: destination_project))
    allow(Issues::ParseDependencies).to receive(:call)
  end

  # @spec CHAT-TOOL-CONFIRMATION-006
  it "keeps the confirmed cross-project destination through dispatch and audit" do
    expect(ChatSessions::AgentLoop.new(chat_session:, llm_client:).run).to be_nil

    pending = chat_session.messages.find_by!(tool_status: "pending")
    expect_pending_destination(pending)
    chat_session.update!(project: later_current_project)
    approve(pending)
    expect_confirmed_destination(pending)
  end

  # @spec CHAT-TOOL-CONFIRMATION-006
  it "keeps the confirmation pending when the destination repository changes before approval" do
    expect(ChatSessions::AgentLoop.new(chat_session:, llm_client:).run).to be_nil

    pending = chat_session.messages.find_by!(tool_status: "pending")
    destination_project.update!(repo: "renamed-crystalball")

    expect_destination_reconfirmation("viamin/renamed-crystalball")
    approve_without_creation(pending)

    expect(pending.reload).to have_attributes(
      tool_status: "pending",
      metadata: hash_including("destination_repository" => "viamin/renamed-crystalball")
    )
    expect(github_client).not_to have_received(:create_issue)
    expect(AccountActivityEvent.where(action: "issue.created")).to be_empty

    approve_without_creation(pending)

    expect(github_client).to have_received(:create_issue).with(
      "viamin/renamed-crystalball", title: "Clarify settings", body: "", labels: [], assignees: []
    ).once
    expect(pending.reload.tool_status).to eq("approved")
  end

  # @spec CHAT-TOOL-CONFIRMATION-006
  it "reconfirms when the destination repository changes during dispatch" do
    expect(ChatSessions::AgentLoop.new(chat_session:, llm_client:).run).to be_nil

    pending = chat_session.messages.find_by!(tool_status: "pending")
    allow(GithubClient).to receive(:new) do
      destination_project.update!(repo: "renamed-during-dispatch")
      github_client
    end

    expect_destination_reconfirmation("viamin/renamed-during-dispatch")
    approve_without_creation(pending)

    expect(pending.reload).to have_attributes(
      tool_status: "pending",
      metadata: hash_including("destination_repository" => "viamin/renamed-during-dispatch")
    )
    expect(github_client).not_to have_received(:create_issue)
    expect(AccountActivityEvent.where(action: "issue.created")).to be_empty
  end

  # @spec CHAT-TOOL-CONFIRMATION-006
  it "rejects an auto-approved issue when the destination repository changes during dispatch" do
    chat_session.update!(auto_approve: true)
    allow(GithubClient).to receive(:new) do
      destination_project.update!(repo: "renamed-during-auto-approval")
      github_client
    end

    ChatSessions::AgentLoop.new(chat_session:, llm_client:).run

    result = chat_session.messages.find_by!(role: "tool", tool_call_id: "create-crystalball-issue").tool_result
    expect(result).to include(
      "status" => "error",
      "error" => "destination_changed",
      "repository" => "viamin/renamed-during-auto-approval"
    )
    expect(github_client).not_to have_received(:create_issue)
    expect(AccountActivityEvent.where(action: "issue.created")).to be_empty
  end

  # @spec CHAT-TOOL-CONFIRMATION-006
  it "returns an invalid result for an auto-approved destination from another account" do
    chat_session.update!(auto_approve: true)
    initial_response[:tool_calls].first[:arguments]["project_id"] = create(:project).id

    ChatSessions::AgentLoop.new(chat_session:, llm_client:).run

    result = chat_session.messages.find_by!(role: "tool", tool_call_id: "create-crystalball-issue").tool_result
    expect(result).to include(
      "status" => "error",
      "error" => "invalid_arguments",
      "message" => "create_issue requires a project_id from this account"
    )
    expect(github_client).not_to have_received(:create_issue)
  end

  # @spec CHAT-TOOL-CONFIRMATION-006
  it "returns a deleted destination to the model instead of creating a destination-less confirmation" do
    expect(ChatSessions::AgentLoop.new(chat_session:, llm_client:).run).to be_nil

    pending = chat_session.messages.find_by!(tool_status: "pending")
    destination_project.destroy!

    approve_without_creation(pending)

    expect(pending.reload.tool_status).to eq("approved")
    expect(chat_session.messages.where(tool_status: "pending")).to be_empty
    expect(chat_session.messages.find_by!(role: "tool", tool_call_id: "create-crystalball-issue").tool_result).to include(
      "status" => "error",
      "error" => "invalid_arguments",
      "message" => "create_issue requires a project_id from this account"
    )
    expect(github_client).not_to have_received(:create_issue)
  end

  # @spec CHAT-TOOL-CONFIRMATION-006
  it "returns an invalid destination to the model without creating an approvable confirmation" do
    initial_response[:tool_calls].first[:arguments]["project_id"] = create(:project).id

    ChatSessions::AgentLoop.new(chat_session:, llm_client:).run

    tool_call = chat_session.messages.find_by!(tool_name: "create_issue", role: "assistant")
    expect(tool_call.tool_status).to be_nil
    expect(tool_call.metadata).not_to include("destination_repository")
    expect(chat_session.messages.where(tool_status: "pending")).to be_empty
    expect(chat_session.messages.find_by!(role: "tool", tool_call_id: "create-crystalball-issue").tool_result).to include(
      "status" => "error",
      "error" => "invalid_arguments",
      "message" => "create_issue requires a project_id from this account"
    )
  end

  # @spec CHAT-TOOL-CONFIRMATION-006
  it "proposes the current project when the request clearly belongs there" do
    initial_response[:content] = "I will file this for Paid."
    initial_response[:tool_calls].first[:arguments]["project_id"] = current_project.id

    expect(ChatSessions::AgentLoop.new(chat_session:, llm_client:).run).to be_nil

    expect(chat_session.messages.find_by!(tool_status: "pending")).to have_attributes(
      tool_arguments: hash_including("project_id" => current_project.id),
      metadata: hash_including("destination_project_id" => current_project.id, "destination_repository" => "paid/paid")
    )
  end

  # @spec CHAT-TOOL-CONFIRMATION-006
  it "asks for the destination without persisting a create_issue call when ownership is unclear" do
    initial_response.replace(
      content: "Should I file this in paid/paid or viamin/crystalball?",
      tool_calls: [],
      tokens_input: 35,
      tokens_output: 12,
      model: "gpt-4o"
    )

    ChatSessions::AgentLoop.new(chat_session:, llm_client:).run

    expect(chat_session.messages.where(tool_name: "create_issue")).to be_empty
    expect(chat_session.messages.last).to have_attributes(
      role: "assistant",
      content: "Should I file this in paid/paid or viamin/crystalball?"
    )
  end

  private

  def expect_pending_destination(pending)
    expect(pending).to have_attributes(
      tool_name: "create_issue",
      tool_arguments: hash_including("project_id" => destination_project.id),
      metadata: hash_including("destination_project_id" => destination_project.id, "destination_repository" => "viamin/crystalball")
    )
  end

  def approve(pending)
    expect {
      described_class.call(chat_session:, tool_call_message: pending, decision: :approve, llm_client:)
    }.to change(AccountActivityEvent, :count).by(1)
  end

  def approve_without_creation(pending)
    described_class.call(chat_session:, tool_call_message: pending, decision: :approve, llm_client:)
  end

  def expect_destination_reconfirmation(repository)
    expect(Rails.logger).to receive(:warn).with(
      message: "chat_tool_confirmation.destination_reconfirmed",
      chat_session_id: chat_session.id,
      tool_name: "create_issue",
      destination_repository: repository
    )
  end

  def expect_confirmed_destination(pending)
    expect(github_client).to have_received(:create_issue).with(
      "viamin/crystalball", title: "Clarify settings", body: "", labels: [], assignees: []
    )
    expect(pending.reload.tool_status).to eq("approved")
    expect(AccountActivityEvent.last).to have_attributes(action: "issue.created", subject: destination_project)
    expect(AccountActivityEvent.last.metadata).to include(
      "project_id" => destination_project.id, "repo" => "viamin/crystalball", "issue_number" => 42
    )
  end
end
