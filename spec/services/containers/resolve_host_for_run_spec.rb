# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::ResolveHostForRun do
  let(:user) { create(:user) }
  let(:account) { user.account }
  let(:project) { create(:project, created_by: user, account:) }
  let(:runner) { create(:runner, user:, runner_key: "claude", auth_type: "subscription") }

  context "with a Claude subscription runner" do # @spec SUBSCRIPTION-RUNNER-AUTH-022
    let(:host) { create(:docker_host, account:) }

    def credential(expiry:, refresh: "refresh")
      create(:runner_credential, account:, runner:, expires_at: expiry,
        token: JSON.generate("claudeAiOauth" => { "accessToken" => "access",
          "refreshToken" => refresh, "expiresAt" => expiry.iso8601 }))
    end

    def resolve
      described_class.call(project:, runner:, account:, requested_container_host: host.identifier)
    end

    before do
      allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:claude).and_return(true)
    end

    it "allows a remote host when an expired native credential can renew before provisioning" do
      credential(expiry: 1.minute.ago)
      expect(resolve.fetch(:container_host)).to eq(host.identifier)
    end

    it "rejects an expired native credential without a refresh grant" do
      credential(expiry: 1.minute.ago, refresh: nil)
      expect { resolve }.to raise_error(described_class::InvalidDockerHostSelectionError)
    end

    it "does not let a newer unusable expiry shadow a fresh credential" do
      credential(expiry: 8.hours.from_now)
      credential(expiry: 1.minute.ago, refresh: nil)
      expect(resolve.fetch(:container_host)).to eq(host.identifier)
    end
  end

  context "with a Codex subscription runner" do # @spec SUBSCRIPTION-RUNNER-AUTH-006
    let(:account) { create(:account) }
    let(:user) { create(:user, account:) }
    let(:project) { create(:project, account:, created_by: user) }
    let(:runner) { create(:runner, user:, runner_key: "codex", auth_type: "subscription") }
    let(:host) { create(:docker_host, account:) }
    let(:valid_codex_auth) { file_fixture("codex_auth_valid.json").read }

    def create_codex_credential(expires_at: nil)
      create(:runner_credential, account:, created_by: user, runner_key: "codex",
        auth_kind: "oauth_token", token: valid_codex_auth, expires_at:)
    end

    it "allows a recoverable expiry on the same hosts as provisioning" do
      create(:runner_credential, account: account, runner: runner,
        token: file_fixture("codex_auth_valid.json").read, expires_at: 1.minute.ago)
      allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:codex).and_return(true)
      expect(described_class.call(project:, runner:, account:, requested_container_host: host.identifier).fetch(:container_host)).to eq(host.identifier)
    end

    it "uses an older fresh credential instead of a newer revoked connection" do
      create(:runner_credential, account: account, runner: runner,
        token: file_fixture("codex_auth_valid.json").read, expires_at: 8.hours.from_now)
      create(:runner_credential, account: account, runner: runner,
        token: file_fixture("codex_auth_valid.json").read, revoked_at: Time.current)
      expect(described_class.call(project:, runner:, account:, requested_container_host: host.identifier).fetch(:container_host)).to eq(host.identifier)
    end

    it "keeps a remote host eligible when a newer expired credential cannot refresh" do
      host = create(:docker_host, account:, identifier: "remote-codex", backend_type: "remote",
        readiness_status: "ready", image_status: "ready", required_network_status: "ready")
      fresh = create_codex_credential
      create_codex_credential(expires_at: 1.minute.ago)
      allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:codex).and_return(false)

      result = described_class.call(project:, runner:, account:, requested_container_host: host.identifier)

      expect(result).to include(container_host: host.identifier)
      expect(Runners::ManagedCredentialLifecycle.credential_for(account:, runner_key: "codex")).to eq(fresh)
    end
  end

  # @spec RUNNER-FALLBACK-027 CONTAINER-RUNTIME-089
  it "leaves inherited placement unresolved until dispatch" do
    create(:docker_host, :local, account:, identifier: "preferred-host",
      readiness_status: "ready", image_status: "ready", required_network_status: "ready")
    account.tenant_setting!.update!(preferred_docker_host_identifier: "preferred-host")

    result = described_class.for_queue(project:, runner:, account:)

    expect(result).to eq(container_host: nil, external_metadata: {})
  end
end
