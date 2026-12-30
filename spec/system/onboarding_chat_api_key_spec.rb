# frozen_string_literal: true

require "rails_helper"
require "warden/test/helpers"

RSpec.describe "Onboarding chat API key step", system_driver: :rack_test, type: :system do
  include Warden::Test::Helpers

  let(:account) { create(:account) }
  let(:owner) { create(:user, :owner, account: account) }

  before do
    Warden.test_mode!
    login_as(owner, scope: :user)
    Onboarding::StartOnboarding.call(account: account)
    Onboarding::CompleteStep.call(account: account, step: "account_profile")
  end

  # @spec DIRECT-OUTBOUND-CATALOG-012
  it "does not offer a retired provider in the welcome-chat provider picker" do
    visit onboarding_path

    provider_options = page.all("select[name='chat_api_key[api_service_type]'] option").map(&:text)

    expect(provider_options).to include(a_string_including("OpenRouter"))
    expect(provider_options).not_to include(a_string_including("InceptionLabs"))
  end

  # @spec DIRECT-OUTBOUND-CATALOG-012
  it "refuses a retired provider key submitted through the welcome chat" do
    visit onboarding_path

    # Submit the provider Paid retired to prove the server refuses it even
    # when the request bypasses the picker.
    page.driver.submit(:patch, onboarding_path,
      "_method" => "patch",
      "authenticity_token" => page.all(:css, %(input[name="authenticity_token"]), visible: false).last["value"],
      "step" => "chat_api_key",
      "chat_api_key[api_service_type]" => "inception",
      "chat_api_key[api_key]" => "sk-inception-test-key")

    expect(page).to have_content("InceptionLabs retired its direct API")
    expect(owner.provider_api_keys.reload).to be_empty
    expect(owner.runners.reload.select(&:api_key?)).to be_empty
  end

  # @spec DIRECT-OUTBOUND-CATALOG-012
  it "still completes the welcome chat for a supported provider" do
    create(:llm_model, :free, :chat_capable, catalog_source: "openrouter_sync")

    visit onboarding_path

    select "OpenRouter", from: "chat_api_key[api_service_type]"
    fill_in "chat_api_key[api_key]", with: "sk-or-welcome-test-key"
    click_button "Start setup chat"

    expect(owner.provider_api_keys.reload.map(&:api_service_type)).to eq([ "openrouter" ])
    expect(owner.runners.reload.map(&:runner_key)).to include("opencode")
    expect(account.chat_sessions.reload.map(&:title)).to eq([ "Welcome to Paid — let's set you up" ])
  end
end
