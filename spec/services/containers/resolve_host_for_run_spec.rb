# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::ResolveHostForRun do
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:project) { create(:project, account: account, created_by: user) }
  let(:runner) { create(:runner, user: user, runner_key: "codex", auth_type: "subscription") }
  let(:valid_codex_auth) { file_fixture("codex_auth_valid.json").read }

  def create_codex_credential(token:, expires_at: nil)
    create(:runner_credential, account: account, created_by: user, runner_key: "codex",
      auth_kind: "oauth_token", token: token, expires_at: expires_at)
  end

  # @spec SUBSCRIPTION-RUNNER-AUTH-006
  it "keeps a remote host eligible with an older fresh credential when a newer expired Codex credential cannot refresh" do
    create(:docker_host, account: account, identifier: "remote-codex", backend_type: "remote",
      readiness_status: "ready", image_status: "ready", required_network_status: "ready")
    fresh = create_codex_credential(token: valid_codex_auth)
    create_codex_credential(token: valid_codex_auth, expires_at: 1.minute.ago)
    allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:codex).and_return(false)

    result = described_class.call(project: project, runner: runner, account: account,
      requested_container_host: "remote-codex")

    expect(result).to include(container_host: "remote-codex")
    expect(Runners::ManagedCredentialLifecycle.credential_for(account: account, runner_key: "codex")).to eq(fresh)
  end
end
