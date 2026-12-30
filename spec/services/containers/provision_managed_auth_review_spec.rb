# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::Provision do # @spec SUBSCRIPTION-RUNNER-AUTH-023
  let(:user) { create(:user) }
  let(:project) { create(:project, account: user.account, created_by: user) }
  let(:runner) { create(:runner, user: user, runner_key: "claude", auth_type: "subscription") }
  let(:run) { create(:agent_run, project: project, runner: runner) }
  let(:container) { instance_double(Docker::Container, id: "review-auth-container") }
  let(:backend) { instance_double(Containers::Backends::Base, identifier: "local", supports_host_paths?: true) }
  let(:service) do
    described_class.new(agent_run: run, backend: backend).tap do |instance|
      allow(instance).to receive_messages(container: container, log_system: nil)
    end
  end
  let(:credential) do
    create(:runner_credential, account: user.account, created_by: user, runner_key: "claude",
      token: file_fixture("claude_credentials_valid.json").read)
  end

  it "preserves provisioning for subscription runners with a different auth contract" do
    run.update!(runner: create(:runner, user: user, runner_key: "cursor", auth_type: "subscription"))
    expect { service.send(:validate_backend_mount_support!) }.not_to raise_error
  end

  it "rejects a changed canonical Claude generation before refreshing or writing native credentials" do
    provenance = RunnerAuthMaterialization.create!(account: user.account, project: project, agent_run: run,
      runner_key: "claude", runner_credential: credential, auth_source: "managed", container_id: container.id,
      credential_updated_at: credential.updated_at, materialized_at: Time.current)
    original_generation = provenance.credential_updated_at
    credential.update!(name: "reconnected login")

    expect(Runners::ManagedCredentialLifecycle).not_to receive(:refresh_if_near_expiry!)
    expect(service).not_to receive(:write_container_file)
    expect { service.send(:materialize_claude_under_lease!, credential) }
      .to raise_error(described_class::ProvisionError, /changed/)
    expect(provenance.reload.credential_updated_at).to eq(original_generation)
  end

  it "requires reprovisioning when Claude reconnects during renewal" do # @spec SUBSCRIPTION-RUNNER-AUTH-019
    credential.update!(expires_at: 1.minute.ago)
    RunnerAuthMaterialization.create!(account: user.account, project: project, agent_run: run,
      runner_key: "claude", runner_credential: credential, auth_source: "managed", container_id: container.id,
      credential_updated_at: credential.updated_at, materialized_at: Time.current)
    allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?).with(:claude).and_return(true)
    allow(AgentHarness::Authentication).to receive(:exchange_refresh_token) do
      RunnerCredential.find(credential.id).update!(name: "reconnected login", expires_at: 12.hours.from_now)
    end

    expect(service).not_to receive(:write_container_file)
    expect { service.send(:materialize_claude_under_lease!, credential) }
      .to raise_error(described_class::ProvisionError, /changed/)
  end

  it "preserves the execution error when shared Claude lease cleanup also fails" do
    lease = double(ensure_owned!: true)
    allow(Runners::ManagedCredentialLifecycle).to receive(:with_managed_auth_lease) do |**_, &block|
      begin
        block.call(lease)
      ensure
        raise IOError, "cleanup failed"
      end
    end
    allow(service).to receive(:record_subscription_lease_attempt!)
    allow(service).to receive(:harvest_managed_subscription_credential!)
    execution_error = RuntimeError.new("execution failed")

    expect do
      service.send(:with_shared_claude_managed_auth_lease, credential, lockfile: "unused", skipped_event: "skipped") do
        raise execution_error
      end
    end.to raise_error do |error|
      expect(error).to equal(execution_error)
      expect(error.cause).to be_nil
    end
  end

  it "does not prepare an unused Codex login while provisioning another runner" do
    user.settings.update!(fallback_enabled: false)
    create(:runner_credential, account: user.account, created_by: user, runner_key: "codex",
      token: file_fixture("codex_auth_valid.json").read)
    expect(service).not_to receive(:materialize_managed_codex_credentials!)
    expect(service).not_to receive(:seed_codex_config!)
    expect { service.send(:seed_codex_credentials!) }.not_to raise_error
  end

  it "does not inject a subscription token into an explicitly configured API-key runner" do
    key = create(:provider_api_key, user: user, api_service_type: "anthropic")
    api_runner = create(:runner, :api_key, user: user, runner_key: "claude", provider_api_key: key)
    run.update!(runner: api_runner)
    credential
    expect(service.send(:claude_subscription_auth?)).to be(false)
    expect(service).not_to receive(:write_container_file)
    expect(service).not_to receive(:materialize_managed_claude_credentials!)
    service.send(:seed_claude_credentials!)
  end

  it "does not expose an unrelated Claude login when fallback is disabled" do
    key = create(:provider_api_key, user: user, api_service_type: "openai")
    api_runner = create(:runner, :api_key, user: user, runner_key: "codex", provider_api_key: key)
    run.update!(runner: api_runner)
    user.settings.update!(fallback_enabled: false)
    credential

    expect(service.send(:claude_subscription_auth?)).to be(false)
    expect(service).not_to receive(:materialize_managed_claude_credentials!)
    service.send(:seed_claude_credentials!)
  end

  it "allows an explicitly configured healthy fallback instead of blocking every host on the primary login" do
    key = create(:provider_api_key, user: user, api_service_type: "openai")
    fallback = create(:runner, :api_key, user: user, runner_key: "codex", provider_api_key: key)
    user.settings.update!(fallback_enabled: true, fallback_runners: [ fallback.routing_key ])

    expect { service.send(:validate_backend_mount_support!) }.not_to raise_error
    unusable = create(:runner_credential, account: user.account, created_by: user, runner_key: "claude",
      token: "sk-ant-oat01-expired", expires_at: 1.hour.ago)
    expect(service.send(:claude_subscription_auth?)).to be(false)
    expect(service).not_to receive(:materialize_managed_claude_credentials!)
    service.send(:seed_claude_credentials!)
    unusable.update!(revoked_at: Time.current)

    run.update!(external_metadata: { "runner_selection_mode" => "selected_only" })
    expect { service.send(:validate_backend_mount_support!) }
      .to raise_error(described_class::ProvisionError, /Runner Logins/)
  end
end
