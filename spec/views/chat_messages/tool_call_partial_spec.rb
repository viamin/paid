# frozen_string_literal: true

require "rails_helper"

RSpec.describe "chat_messages/_tool_call", :no_db, type: :view do
  def tool_message(**attrs)
    defaults = {
      role: "tool",
      id: 1,
      tool_name: "grep_repo",
      tool_status: nil,
      tool_result: { "total_count" => 3 },
      tool_arguments: nil,
      content: nil,
      metadata: {}
    }

    Struct.new(*defaults.keys, keyword_init: true) do
      def pending_confirmation?
        tool_status == "pending"
      end

      def token_limit_error? = false

      def rate_limit_paused? = false

      def provider_error_notice? = false

      def pending_confirmation_notice? = false

      def stalled_turn_notice? = false

      def chat_turn_failure_notice? = false

      def groupable_tool?
        (tool_name.present? || role == "tool") && !pending_confirmation? && !transcript_notice?
      end

      def transcript_notice?
        token_limit_error? || rate_limit_paused? || provider_error_notice? || pending_confirmation_notice? || stalled_turn_notice?
      end
    end.new(**defaults.merge(attrs))
  end

  def configuration_profile_tool_message
    tool_message(
      role: "tool",
      tool_status: nil,
      tool_name: "plan_configuration_profile",
      tool_result: {
        "profile_id" => "solo_automated",
        "profile_name" => "Solo Automated",
        "project_id" => 42,
        "changes" => [
          { "key" => "auto_pick_enabled", "from" => false, "to" => true, "level" => "project" }
        ],
        "skipped_levels" => [
          { "level" => "tenant", "reason" => "Not authorized to update tenant settings" }
        ],
        "unmet_prerequisites" => [],
        "applied_overrides" => {}
      },
      tool_arguments: nil
    )
  end

  it "collapses completed tool results by default" do
    render partial: "chat_messages/tool_call", locals: { message: tool_message }

    expect(rendered).to include("grep_repo")
    expect(rendered).to include("3 matches")
    expect(rendered).to include("completed")
    expect(rendered).not_to match(/<details[^>]*open/)
  end

  # @spec CHAT-API-024 — Consecutive non-pending tool transcript rows share
  # quiet chrome while preserving the individual cards inside it.
  it "renders a low-contrast collapsed container around a tool run" do
    render partial: "chat_messages/tool_call_group", locals: {
      messages: [ tool_message, tool_message(tool_name: "read_repo_file") ]
    }

    expect(rendered).to include('data-chat-tool-group')
    expect(rendered).to include("2 tool actions")
    expect(Nokogiri::HTML.fragment(rendered).at_css("details.group.max-w-3xl[data-chat-tool-group]")).to be_present
    expect(rendered).not_to match(/<details class="group max-w-3xl[^>]*border-l/)
    expect(rendered.scan('data-chat-tool-card').size).to eq(2)
    expect(rendered).not_to match(/<details[^>]*data-chat-tool-group[^>]*open/)
  end

  # @spec CHAT-API-024
  it "splits a tool run at a pending confirmation" do
    pending = tool_message(role: "assistant", tool_status: "pending", tool_result: nil)
    segments = []

    view.each_chat_transcript_segment([ tool_message, pending, tool_message ]) { |segment| segments << segment }

    expect(segments.map(&:size)).to eq([ 1, 1, 1 ])
    expect(segments[1]).to eq([ pending ])
  end

  # @spec PARTIAL-CLOSEOUT-017 — executed write tools that queued a run are
  # distinguished from ordinary completed results.
  it "labels a queued run result distinctly" do
    render partial: "chat_messages/tool_call", locals: {
      message: tool_message(
        tool_name: "request_issue_continuation",
        tool_result: { "request_id" => 7, "agent_run_id" => 55, "status" => "queued" }
      )
    }

    expect(rendered).to include("queued")
    expect(rendered).not_to include(">completed<")
  end

  # @spec PARTIAL-CLOSEOUT-017
  it "labels a refused confirmation as refused" do
    render partial: "chat_messages/tool_call", locals: {
      message: tool_message(
        role: "assistant",
        tool_status: "denied",
        tool_name: "trigger_agent_run",
        tool_arguments: { "issue_id" => 42 },
        tool_result: nil
      )
    }

    expect(rendered).to include("refused")
  end

  # @spec PARTIAL-CLOSEOUT-017 — proposed read-only calls are visibly
  # distinct from executed ones.
  it "labels an unanswered proposed call as proposed" do
    render partial: "chat_messages/tool_call", locals: {
      message: tool_message(
        role: "assistant",
        tool_status: nil,
        tool_name: "search_code",
        tool_arguments: { "query" => "paid" },
        tool_result: nil
      )
    }

    expect(rendered).to include("proposed")
  end

  # @spec CHAT-API-020
  it "gives non-pending tool calls a muted left-railed silhouette" do
    render partial: "chat_messages/tool_call", locals: { message: tool_message }

    expect(rendered).to include("border-gray-300")
    expect(rendered).to include("border-l-4")
    expect(rendered).to include("border-l-gray-400")
    expect(rendered).to include("bg-gray-50")
    expect(rendered).to include('text-gray-600"> · 3 matches')
    expect(rendered).to include("rounded-lg bg-gray-950")
  end

  it "summarizes workspace grep results that report total_matches" do
    render partial: "chat_messages/tool_call", locals: {
      message: tool_message(
        tool_name: "grep_workspace",
        tool_result: { "total_matches" => 3, "matches" => [ { "path" => "README.md" } ] }
      )
    }

    expect(rendered).to include("grep_workspace")
    expect(rendered).to include("3 matches")
  end

  # @spec CHAT-API-020
  it "keeps pending confirmations open with their amber treatment" do
    render partial: "chat_messages/tool_call", locals: {
      message: tool_message(
        role: "assistant",
        tool_status: "pending",
        tool_name: "trigger_agent_run",
        tool_arguments: { "issue_id" => 42 },
        tool_result: nil
      )
    }

    expect(rendered).to match(/<details[^>]*open/)
    expect(rendered).to include("border-gray-200 bg-white/80 shadow-sm shadow-gray-100/60 ring-2 ring-amber-300")
    expect(rendered).not_to include("border-l-4")
    expect(rendered).to include("Assistant wants to run this action")
  end

  # @spec PARTIAL-CLOSEOUT-017
  it "states on the pending card that the action has not run" do
    render partial: "chat_messages/tool_call", locals: {
      message: tool_message(
        role: "assistant",
        tool_status: "pending",
        tool_name: "request_issue_continuation",
        tool_arguments: { "project_id" => 1, "issue_id" => 42 },
        tool_result: nil
      )
    }

    expect(rendered).to include("awaiting confirmation")
    expect(rendered).to include("No action has run yet")
  end

  # @spec CHAT-TOOL-CONFIRMATION-006
  it "names the destination repository on a pending issue confirmation" do
    render partial: "chat_messages/tool_call", locals: {
      message: tool_message(
        role: "assistant",
        tool_status: "pending",
        tool_name: "create_issue",
        tool_arguments: { "project_id" => 2, "title" => "Improve settings" },
        tool_result: nil,
        metadata: { "destination_repository" => "paid/paid" }
      )
    }

    expect(rendered).to include("Destination repository:")
    expect(rendered).to include("paid/paid")
  end

  it "renders field from/to diffs for configuration profile plans" do
    render partial: "chat_messages/tool_call", locals: { message: configuration_profile_tool_message }

    expect(rendered).to include("Configuration Profile Plan")
    expect(rendered).to include("Solo Automated for project #42")
    expect(rendered).to include("Auto-pick issues")
    expect(rendered).to include("project settings")
    expect(rendered).to include("Tenant settings skipped")
    expect(rendered).to include("Not authorized to update tenant settings")
    expect(rendered).to include("From:")
    expect(rendered).to include("To:")
    expect(rendered).not_to include("Prerequisites")
  end
end
