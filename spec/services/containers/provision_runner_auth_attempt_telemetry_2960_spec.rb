# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

RSpec.describe Containers::Provision do
  let(:remote_backend) do
    instance_double(
      Containers::Backends::RemoteDocker,
      identifier: "elguapo",
      remote?: true,
      supports_host_paths?: false
    )
  end

  let(:local_backend) do
    instance_double(
      Containers::Backends::Base,
      identifier: "local",
      remote?: false,
      supports_host_paths?: true,
      exec_in_container: [ [], [], 0 ]
    )
  end

  let(:account) { create(:account) }
  let(:project) do
    create(:project,
      account: account,
      created_by: create(:user, account: account))
  end

  let(:runner) { create(:runner, user: project.created_by, runner_key: "claude", auth_type: "subscription") }
  let(:agent_run) { create(:agent_run, project: project, runner: runner) }

  before do
    allow(Runners::ManagedCredentialLifecycle).to receive(:managed_auth_redis).and_return(instance_double(Redis, set: true, eval: 1))
  end


  def create_remote_safe_claude_credential
    create_claude_credential(token: JSON.generate(
      "claudeAiOauth" => {
        "accessToken" => "managed-access",
        "refreshToken" => "managed-refresh",
        "expiresAt" => 12.hours.from_now.iso8601
      }
    ))
  end

  def create_claude_credential(token:)
    create(
      :runner_credential,
      account: project.account,
      created_by: project.created_by,
      runner_key: "claude",
      auth_kind: "oauth_token",
      token: token
    )
  end

  describe "validate_backend_mount_support! telemetry" do
    it "records a managed eligibility attempt when a remote-safe RunnerCredential exists" do
      create_remote_safe_claude_credential
      svc = described_class.new(agent_run: agent_run, project: project, backend: remote_backend)

      expect { svc.send(:validate_backend_mount_support!) }.not_to raise_error

      attempt = RunnerAuthAttempt.where(runner_key: "claude").last
      expect(attempt).not_to be_nil
      expect(attempt.attempt_stage).to eq("eligibility")
      expect(attempt.auth_source).to eq("managed")
      expect(attempt.materialization_mode).to eq("native_file")
      expect(attempt.container_host).to eq("elguapo")
      expect(attempt.result).to eq("materialized")
      expect(attempt.account).to eq(account)
      expect(attempt.project).to eq(project)
    end

    # @spec SUBSCRIPTION-RUNNER-AUTH-022
    it "records a managed eligibility attempt for an expired refreshable RunnerCredential" do
      create_remote_safe_claude_credential
      RunnerCredential.update_all(expires_at: 1.hour.ago)
      svc = described_class.new(agent_run: agent_run, project: project, backend: remote_backend)

      expect { svc.send(:validate_backend_mount_support!) }.not_to raise_error

      attempt = RunnerAuthAttempt.where(runner_key: "claude").last
      expect(attempt).not_to be_nil
      expect(attempt.auth_source).to eq("managed")
      expect(attempt.materialization_mode).to eq("native_file")
      expect(attempt.result).to eq("materialized")
      expect(attempt.failure_reason).to be_nil
    end

    it "records a managed eligibility attempt with credential_expired when the latest RunnerCredential is revoked" do
      create_remote_safe_claude_credential
      RunnerCredential.update_all(revoked_at: 1.minute.ago)
      svc = described_class.new(agent_run: agent_run, project: project, backend: remote_backend)

      expect {
        svc.send(:validate_backend_mount_support!)
      }.to raise_error(Containers::Provision::ProvisionError)

      attempt = RunnerAuthAttempt.where(runner_key: "claude").last
      expect(attempt).not_to be_nil
      expect(attempt.auth_source).to eq("managed")
      expect(attempt.materialization_mode).to eq("native_file")
      expect(attempt.result).to eq("failed")
      expect(attempt.failure_reason).to eq("credential_expired")
    end

    it "classifies an internally-expired non-refreshable Claude credential as managed, not host_forwarded" do
      # Expired token (past expiresAt) + no refreshToken. Eligibility must keep
      # it `:managed` with credential_state `:expired` (-> credential_expired)
      # rather than reclassifying as host_forwarded (-> requires_host_bind_mount).
      create_claude_credential(token: JSON.generate(
        "claudeAiOauth" => { "accessToken" => "expired-unrefreshable-access", "expiresAt" => "2000-01-01T00:00:00Z" }
      ))
      RunnerCredential.update_all(expires_at: 1.hour.ago)
      svc = described_class.new(agent_run: agent_run, project: project, backend: remote_backend)

      expect {
        svc.send(:validate_backend_mount_support!)
      }.to raise_error(Containers::Provision::ProvisionError)

      attempt = RunnerAuthAttempt.where(runner_key: "claude").last
      expect(attempt).not_to be_nil
      expect(attempt.auth_source).to eq("managed")
      expect(attempt.result).to eq("failed")
      expect(attempt.failure_reason).to eq("credential_expired")
    end

    it "records a missing managed login on local and remote backends" do # @spec SUBSCRIPTION-RUNNER-AUTH-023
      [ local_backend, remote_backend ].each do |backend|
        svc = described_class.new(agent_run: agent_run, project: project, backend: backend)
        expect { svc.send(:validate_backend_mount_support!) }
          .to raise_error(Containers::Provision::ProvisionError, /Runner Logins/)
        expect(RunnerAuthAttempt.where(attempt_stage: "eligibility").last)
          .to have_attributes(auth_source: "none", failure_reason: "managed_auth_missing", result: "failed")
      end
    end
  end

  describe "managed Claude materialization telemetry" do
    let(:agent_run) { create(:agent_run, project: project) }

    it "records a managed env-token materialization attempt with no secrets in the row" do
      credential = create_remote_safe_claude_credential
      svc = described_class.new(agent_run: agent_run, project: project, backend: local_backend)
      allow(svc).to receive(:write_container_file)
      allow(svc).to receive(:log_system)

      svc.send(:seed_claude_credentials!)

      attempt = RunnerAuthAttempt.where(attempt_stage: "materialization", runner_key: "claude").last
      expect_attempt_to_be_secret_free(attempt, credential)
    end
  end

  def expect_attempt_to_be_secret_free(attempt, credential)
    expect(attempt).not_to be_nil
    expect(attempt.auth_source).to eq("managed")
    expect(attempt.materialization_mode).to be_in(%w[env native_file])
    expect(attempt.runner_credential).to eq(credential)
    expect(attempt.result).to eq("materialized")

    serialized = attempt.attributes.values.compact.map(&:to_s).join("\n")
    expect(serialized).not_to include("managed-access")
    expect(serialized).not_to include("managed-refresh")
    expect(serialized).not_to match(/Bearer\s+/)

    serialized_metadata = attempt.metadata.to_s
    expect(serialized_metadata).not_to include("managed-access")
    expect(serialized_metadata).not_to include("managed-refresh")
  end
end
