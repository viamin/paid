# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Account API runner placement", type: :request do
  let(:account) { create(:account) }
  let(:user) { create(:user, :owner, account: account) }
  let!(:setting) { create(:tenant_setting, account: account) }
  let!(:host) { create(:docker_host, account: account, identifier: "remote") }

  before do
    sign_in user
    allow(Containers.host_registry).to receive(:host).and_return(nil)
    allow(Containers.host_registry).to receive(:host).with("remote").and_return(Object.new)
  end

  # @spec CONTAINER-RUNTIME-089
  it "saves and displays the account API preference independently from the shared preference" do
    patch account_docker_host_preferences_path,
      params: { tenant_setting: { api_runner_docker_host_identifier: host.identifier } }

    expect(response).to redirect_to(docker_hosts_path)
    expect(setting.reload.api_runner_docker_host_identifier).to eq("remote")
    expect(setting.preferred_docker_host_identifier).to be_nil
    follow_redirect!
    selected = Nokogiri::HTML(response.body).at_css("#tenant_setting_api_runner_docker_host_identifier option[selected]")
    expect(selected["value"]).to eq(host.identifier)
  end

  # @spec CONTAINER-RUNTIME-089
  it "rejects a host belonging to another account" do
    other = create(:docker_host, identifier: "foreign")

    patch account_docker_host_preferences_path,
      params: { tenant_setting: { api_runner_docker_host_identifier: other.identifier } }

    expect(response).to have_http_status(:unprocessable_content)
    expect(setting.reload.api_runner_docker_host_identifier).to be_nil
  end

  # @spec CONTAINER-RUNTIME-089
  it "rejects an enabled account host absent from the runtime registry" do
    unconfigured = create(:docker_host, account: account, identifier: "record-only")

    patch account_docker_host_preferences_path,
      params: { tenant_setting: { api_runner_docker_host_identifier: unconfigured.identifier } }

    expect(response).to have_http_status(:unprocessable_content)
    expect(setting.reload.api_runner_docker_host_identifier).to be_nil
    expect(response.body).to include("Unable to save account Docker host preferences.")
  end

  # @spec CONTAINER-RUNTIME-089
  it "prevents ordinary members from changing placement policy" do
    sign_out user
    sign_in create(:user, account: account)

    patch account_docker_host_preferences_path,
      params: { tenant_setting: { api_runner_docker_host_identifier: host.identifier } }

    expect(response).to have_http_status(:found)
    expect(flash[:alert]).to be_present
    expect(setting.reload.api_runner_docker_host_identifier).to be_nil
  end
end
