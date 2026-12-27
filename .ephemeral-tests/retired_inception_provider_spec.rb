# frozen_string_literal: true

require "rails_helper"
require "warden/test/helpers"

# PR-only walkthrough for #6555: new, existing and historical InceptionLabs
# configurations after the Mercury API shutdown.
RSpec.describe "Retired InceptionLabs configurations", system_driver: :rack_test, type: :system do
  include Warden::Test::Helpers

  let(:account) { create(:account) }
  let(:owner) { create(:user, :owner, account: account) }
  let(:project) { create(:project, account: account, created_by: owner) }

  before do
    Warden.test_mode!
    login_as(owner, scope: :user)
  end

  it "does not offer InceptionLabs for a new key or runner" do
    RetiredApiProviders.create_api_key(user: owner)

    visit new_provider_api_key_path
    expect(page.all("select[name='provider_api_key[api_service_type]'] option").map(&:text))
      .not_to include("InceptionLabs")

    visit new_runner_path
    expect(page).to have_no_css("#runner_provider_api_key_id optgroup[label^='InceptionLabs']")
  end

  it "lets the owner understand, rename, replace and delete a saved key with no runner" do
    api_key = RetiredApiProviders.create_api_key(user: owner)

    visit provider_api_keys_path
    expect(page).to have_content("Provider Retired")

    visit provider_api_key_path(api_key)
    expect(page).to have_content("InceptionLabs shut down the Mercury API")

    visit edit_provider_api_key_path(api_key)
    fill_in "provider_api_key[name]", with: "Old Mercury key"
    click_button "Update API Key"
    expect(api_key.reload.name).to eq("Old Mercury key")

    visit edit_provider_api_key_path(api_key)
    select "OpenRouter", from: "provider_api_key[api_service_type]"
    click_button "Update API Key"
    expect(page).to have_content("must be replaced with a key for the new provider")
    expect(api_key.reload.api_service_type).to eq("inception")

    visit provider_api_key_path(api_key)
    click_button "Delete"
    expect(ProviderApiKey.exists?(api_key.id)).to be(false)
  end

  it "blocks an existing runner, keeps its history and lets the owner delete it" do
    runner = RetiredApiProviders.create_runner(user: owner, runner_key: "kilocode")
    agent_run = create(:agent_run, project: project, runner: runner)

    expect(UserSetting.enabled_agent_runners(owner, identifiers: true)).not_to include(runner.routing_key)
    expect { runner.agent_harness_runner_runtime }.to raise_error(AgentHarness::ConfigurationError, /InceptionLabs/)

    visit runners_path
    expect(page).to have_content("Provider Retired")

    visit edit_runner_path(runner)
    expect(page).to have_content("InceptionLabs shut down the Mercury API")

    visit project_agent_run_path(project, agent_run)
    expect(page.status_code).to eq(200)

    visit runners_path
    within(find("tr", text: runner.display_name)) { click_button "Delete" }
    expect(Runner.with_discarded.find(runner.id)).to be_discarded
    expect(agent_run.reload.runner_id).to eq(runner.id)
  end
end
