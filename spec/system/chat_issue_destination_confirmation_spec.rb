# frozen_string_literal: true

require "rails_helper"
require "warden/test/helpers"

RSpec.describe "Chat issue destination confirmation", type: :system do
  include Warden::Test::Helpers

  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, account:) }
  let(:chat_session) { create(:chat_session, account:, created_by: user) }

  before do
    driven_by :rack_test
    Warden.test_mode!
    login_as(user, scope: :user)
    create(:chat_message,
      chat_session:,
      role: "assistant",
      content: nil,
      tool_name: "create_issue",
      tool_call_id: "create-issue",
      tool_arguments: { "project_id" => 42, "title" => "Clarify settings" },
      tool_status: "pending",
      metadata: { "destination_project_id" => 42, "destination_repository" => "viamin/crystalball" })
  end

  after { Warden.test_reset! }

  # @spec CHAT-TOOL-CONFIRMATION-006
  it "shows the repository that approval will create the issue in" do
    visit chat_session_path(chat_session, format: :html)

    expect(page).to have_text("Destination repository: viamin/crystalball")
    expect(page).to have_button("Approve")
  end
end
