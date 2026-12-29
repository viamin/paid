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

  describe "failed Claude renewal during initial provisioning" do # @spec RUNNER-FALLBACK-024
    let(:fallback) do
      key = create(:provider_api_key, user: user, api_service_type: "openai")
      create(:runner, :api_key, user: user, runner_key: "codex", provider_api_key: key)
    end

    before do
      user.settings.update!(fallback_enabled: true, fallback_runners: [ fallback.routing_key ])
      create(:runner_credential, account: user.account, created_by: user, runner_key: "claude",
        token: file_fixture("claude_credentials_expired.json").read)
      allow(AgentHarness::Authentication).to receive(:exchange_refresh_token).with(:claude)
        .and_raise(AgentHarness::AuthenticationError, "renewal failed")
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
  end
end
