# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::Provision do
  let(:user) { create(:user) }
  let(:project) { create(:project, account: user.account, created_by: user) }
  let(:runner) { user.runners.find_by!(runner_key: "claude", auth_type: "subscription") }
  let(:run) { create(:agent_run, project: project, runner: runner) }
  let(:container) { instance_double(Docker::Container, id: "review-auth-container") }
  let(:backend) { instance_double(Containers::Backends::Base, identifier: "local", supports_host_paths?: true) }
  let(:service) do
    described_class.new(agent_run: run, backend: backend).tap do |instance|
      allow(instance).to receive_messages(container: container, log_system: nil)
    end
  end

  before do
    allow(Runners::ManagedCredentialLifecycle).to receive(:managed_auth_redis).and_return(instance_double(Redis, set: true, eval: 1))
  end

  describe "failed Claude renewal during initial provisioning" do # @spec RUNNER-FALLBACK-026
    let(:fallback) do
      key = create(:provider_api_key, user: user, api_service_type: "openai")
      create(:runner, :api_key, user: user, runner_key: "codex", provider_api_key: key)
    end

    before do
      user.settings.update!(fallback_enabled: true, fallback_runners: [ fallback.routing_key ])
      create(:runner_credential, account: user.account, created_by: user, runner_key: "claude",
        token: file_fixture("claude_credentials_expired.json").read)
      allow(Runners::RefreshClaudeCredential).to receive(:call).and_return(false)
      allow(service).to receive(:write_container_file)
    end

    it "keeps the container available for a configured fallback and records the failed exchange" do
      expect(service.send(:claude_subscription_auth?)).to be(true)
      service.send(:seed_claude_credentials!)

      expect(service).not_to have_received(:write_container_file)
      expect(RunnerAuthAttempt.exists?(agent_run: run, runner_key: "claude", result: "refresh_failed")).to be(true)
      expect(RunnerAuthMaterialization.find_by!(agent_run: run, runner_key: "claude", container_id: container.id))
        .to have_attributes(auth_source: "none", runner_credential_id: nil)
    end

    it "fails provisioning when the only fallback cannot serve the requested tier" do
      create(:model_selection, agent_run: run, tier: "high")
      allow(Runners::TierCapability).to receive(:supports_tier?).with(fallback, "high", user: user).and_return(false)
      expect { service.send(:seed_claude_credentials!) }
        .to raise_error(described_class::ProvisionError, /renewal is temporarily unavailable/)
    end

    it "does not bypass a failed renewal on a container already bound to a login" do
      login = RunnerCredential.find_by!(account: user.account, runner_key: "claude")
      RunnerAuthMaterialization.create!(account: user.account, project: project, agent_run: run,
        runner_key: "claude", runner_credential: login, auth_source: "managed", container_id: container.id,
        credential_updated_at: login.updated_at, materialized_at: Time.current)
      expect { service.send(:seed_claude_credentials!) }
        .to raise_error(described_class::ProvisionError, /renewal is temporarily unavailable/)
    end

    it "fails provisioning for a pinned runner" do
      run.update!(external_metadata: { "runner_selection_mode" => "selected_only" })
      expect { service.send(:seed_claude_credentials!) }
        .to raise_error(described_class::ProvisionError, /renewal is temporarily unavailable/)
    end

    it "fails provisioning when fallback is disabled" do
      user.settings.update!(fallback_enabled: false)
      expect { service.send(:seed_claude_credentials!) }
        .to raise_error(described_class::ProvisionError, /renewal is temporarily unavailable/)
    end

    it "keeps a healthy non-Claude primary available when the Claude renewal fails" do
      run.update!(runner: fallback)
      user.settings.update!(fallback_runners: [ runner.routing_key ])

      expect { service.send(:seed_claude_credentials!) }.not_to raise_error
      expect(Runners::RefreshClaudeCredential).not_to have_received(:call)
      expect(service).not_to have_received(:write_container_file)
    end

    it "does not depend on an unused Claude login when fallbacks are disabled" do
      run.update!(runner: fallback)
      user.settings.update!(fallback_enabled: false)
      expect(service.send(:claude_subscription_auth?)).to be(false)
      expect { service.send(:seed_claude_credentials!) }.not_to raise_error
      expect(Runners::RefreshClaudeCredential).not_to have_received(:call)
      expect(service).not_to have_received(:write_container_file)
    end
  end

  describe "a Claude API-key primary with a configured Claude subscription fallback" do # @spec RUNNER-FALLBACK-026
    let(:api_key_runner) do
      key = create(:provider_api_key, user: user, api_service_type: "anthropic")
      create(:runner, :api_key, user: user, runner_key: "claude", provider_api_key: key)
    end

    before do
      run.update!(runner: api_key_runner)
      user.settings.update!(fallback_enabled: true, fallback_runners: [ runner.routing_key ])
      create(:runner_credential, account: user.account, created_by: user, runner_key: "claude",
        token: file_fixture("claude_credentials_valid.json").read)
      allow(ENV).to receive(:[]).with("CLAUDE_CONFIG_DIR").and_return(nil)
      allow(service).to receive(:claude_local_config_path).and_return(nil)
      allow(service).to receive(:write_container_file)
    end

    it "keeps the subscription login available for the configured fallback" do
      expect(service.send(:claude_subscription_auth?)).to be(true)

      service.send(:seed_claude_credentials!)

      expect(service).to have_received(:write_container_file).with(
        "/home/agent/.claude/.credentials.json", include("valid-access-token")
      )
    end

    it "does not request the subscription login without an eligible subscription fallback" do
      runner.update!(enabled_for_fallback: false)

      expect(service.send(:claude_subscription_auth?)).to be(false)
    end
  end
end
