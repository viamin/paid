# frozen_string_literal: true

require "rails_helper"
require "warden/test/helpers"

RSpec.describe "Onboarding starter questions", type: :system do
  include Warden::Test::Helpers

  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, account:, password: "password123") }

  before do
    Warden.test_mode!
    login_as(user, scope: :user)
  end

  after { Warden.test_reset! }

  # @spec ONBOARD-CHAT-016
  it "shows an empty welcome chat's starter questions without replacing the custom-message composer" do
    session = create(:chat_session, account:, created_by: user,
      metadata: { "onboarding" => true }, title: "Welcome to Paid — let's set you up")

    visit chat_session_path(session, format: :html)

    expect(page).to have_button("Help me set up my first project")
    expect(page).to have_button("What can Paid do?")
    expect(page).to have_button("What’s left to set up?")
    expect(page).to have_field("Message")
  end
end
