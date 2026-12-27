# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Runner OAuth connections", system_driver: :rack_test, type: :system do
  let!(:account) { create(:account) }
  let!(:owner_user) do
    create(:user, :owner, account: account, email: "owner@example.com", password: "password123")
  end

  def sign_in_as(user)
    visit new_user_session_path
    fill_in "Email", with: user.email
    fill_in "Password", with: "password123"
    click_button "Sign in"
  end

  # @spec SUBSCRIPTION-RUNNER-AUTH-017
  it "shows the saved runner OAuth connection after a completed browser login" do
    runner = owner_user.runners.find_or_create_by!(runner_key: "claude")
    credential = create(:runner_credential, account: account, created_by: owner_user,
      runner_key: "claude", name: "Claude Browser Login", token: "browser-runner-oauth-secret",
      expires_at: 2.days.from_now, metadata: { "source" => "browser_completed_login" })
    login_session = create(:claude_login_session, account: account, created_by: owner_user,
      status: "completed", runner_credential: credential)

    sign_in_as(owner_user)
    visit claude_login_session_path(login_session.external_id)

    expect(page).to have_current_path(integration_credentials_path(category: "llm_provider", service_key: "claude"))
    expect(page).to have_content("connected successfully")
    expect(page).to have_content("Runner OAuth connections")
    expect(page).to have_content(credential.name)
    expect(page).to have_content("Stored securely; token material is never shown.")
    expect(page).to have_link("Manage or revoke", href: runner_runner_credential_path(runner, credential))
    expect(page).not_to have_content(credential.token)
  end
end
