# frozen_string_literal: true

require "rails_helper"
require "json"
require "tmpdir"

RSpec.describe Containers::Provision do # @spec SUBSCRIPTION-RUNNER-AUTH-003
  let(:local_backend) do
    instance_double(
      Containers::Backends::Base,
      identifier: "local",
      remote?: false,
      supports_host_paths?: true
    )
  end

  let(:account) { create(:account) }
  let(:project) do
    create(:project,
      account: account,
      created_by: create(:user, account: account))
  end
  let(:agent_run) { create(:agent_run, project: project) }

  let(:gemini_payload) do
    JSON.generate(
      "access_token" => "ya29.managed-gemini-access",
      "refresh_token" => "1//managed-gemini-refresh",
      "scope" => "https://www.googleapis.com/auth/cloud-platform",
      "token_type" => "Bearer",
      "expiry_date" => 4102444800000
    )
  end

  let(:copilot_payload) do
    JSON.generate(
      "oauth_token" => "tid=managed-copilot-oauth;exp=4102444800",
      "refresh_token" => "managed-copilot-refresh",
      "expires_at" => "2100-01-01T00:00:00Z"
    )
  end

  def create_managed_credential(runner_key:, token:)
    create(
      :runner_credential,
      account: project.account,
      created_by: project.created_by,
      runner_key: runner_key,
      auth_kind: "oauth_token",
      token: token
    )
  end

  def stub_managed_subscription_runner_auth(enabled)
    allow(FeatureFlags).to receive(:enabled?)
      .with(:managed_subscription_runner_auth, project: project)
      .and_return(enabled)
  end

  shared_examples "managed native-file materialization" do |runner_key:, seed_method:, native_path:, token_value:|
    it "writes the minimal native config and records a managed materialization row" do
      stub_managed_subscription_runner_auth(true)
      credential = create_managed_credential(runner_key: runner_key, token: send("#{runner_key}_payload"))

      svc = described_class.new(agent_run: agent_run, project: project, backend: local_backend)
      written = []
      allow(svc).to receive(:write_container_file) { |path, content| written << [ path, content ] }
      allow(svc).to receive(:log_system)

      svc.send(seed_method)

      expect(written).to include([ native_path, anything ])
      _, content = written.find { |path, _| path == native_path }
      expect(content).to include(token_value)

      attempt = RunnerAuthAttempt.where(attempt_stage: "materialization", runner_key: runner_key).last
      expect(attempt).not_to be_nil
      expect(attempt.auth_source).to eq("managed")
      expect(attempt.materialization_mode).to eq("native_file")
      expect(attempt.runner_credential).to eq(credential)
      expect(attempt.result).to eq("materialized")
    end

    it "records no secrets in the materialization telemetry row" do
      stub_managed_subscription_runner_auth(true)
      create_managed_credential(runner_key: runner_key, token: send("#{runner_key}_payload"))

      svc = described_class.new(agent_run: agent_run, project: project, backend: local_backend)
      allow(svc).to receive(:write_container_file)
      allow(svc).to receive(:log_system)

      svc.send(seed_method)

      attempt = RunnerAuthAttempt.where(attempt_stage: "materialization", runner_key: runner_key).last
      serialized = attempt.attributes.values.compact.map(&:to_s).join("\n")

      expect(serialized).not_to include(token_value)
      expect(attempt.metadata.to_s).not_to include(token_value)
    end
  end

  %w[gemini copilot].each do |runner_key|
    describe "managed #{runner_key} materialization" do
      let(:runner) { create(:runner, user: project.created_by, runner_key: runner_key, auth_type: "subscription") }
      let(:agent_run) { create(:agent_run, project: project, runner: runner) }

      let(:native_path) { runner_key == "gemini" ? "/home/agent/.gemini/oauth_creds.json" : "/home/agent/.copilot/config.json" }
      let(:token_value) { runner_key == "gemini" ? "ya29.managed-gemini-access" : "tid=managed-copilot-oauth" }
      let(:seed_method) { "seed_#{runner_key}_credentials!" }

      it_behaves_like "managed native-file materialization", runner_key: runner_key,
        seed_method: "seed_#{runner_key}_credentials!",
        native_path: runner_key == "gemini" ? "/home/agent/.gemini/oauth_creds.json" : "/home/agent/.copilot/config.json",
        token_value: runner_key == "gemini" ? "ya29.managed-gemini-access" : "tid=managed-copilot-oauth"

      it "uses managed credentials even when the retired rollout flag is disabled" do # @spec SUBSCRIPTION-RUNNER-AUTH-020
        stub_managed_subscription_runner_auth(false)
        create_managed_credential(runner_key: runner_key, token: send("#{runner_key}_payload"))
        svc = described_class.new(agent_run: agent_run, project: project, backend: local_backend)
        allow(svc).to receive(:write_container_file)
        svc.send(seed_method)
        expect(svc).to have_received(:write_container_file).with(native_path, include(token_value))
      end

      it "does not write native auth or emit host telemetry without managed credentials" do
        svc = described_class.new(agent_run: agent_run, project: project, backend: local_backend)
        expect(svc).not_to receive(:write_container_file)
        expect { svc.send(seed_method) }.not_to change(RunnerAuthAttempt, :count)
        expect(svc.send("#{runner_key}_subscription_auth?")).to be(false)
      end

      it "rejects malformed managed payloads without a host fallback" do
        create_managed_credential(runner_key: runner_key, token: '{"unexpected":true}')
        svc = described_class.new(agent_run: agent_run, project: project, backend: local_backend)
        expect(svc).not_to receive(:write_container_file)
        expect(svc.send("#{runner_key}_subscription_auth?")).to be(false)
        svc.send(seed_method)
      end
    end
  end
end
