# frozen_string_literal: true

require "rails_helper"

RSpec.describe Runners::SubscriptionAuthEligibility do # @spec SUBSCRIPTION-RUNNER-AUTH-023
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account) }
  let(:project) { create(:project, account: account, created_by: user) }
  let(:backend) { instance_double(Containers::Backends::Base, identifier: "local", supports_host_paths?: true) }

  # @spec SUBSCRIPTION-RUNNER-AUTH-001
  %w[opencode omp].each do |key|
    [ true, false ].each do |local|
      it "allows managed #{key} only on a supported local backend (local=#{local})" do
        token = file_fixture(key == "opencode" ? "codex_auth_valid.json" : "claude_credentials_valid.json").read
        create(:runner_credential, account: account, created_by: user, runner_key: key, token: token)
        placement = instance_double(Containers::Backends::Base, identifier: local ? "local" : "remote",
          supports_host_paths?: local)
        source = described_class.resolve_source(account: account, runner_key: key)

        result = described_class.call(backend: placement, auth_source: source)

        expect(result.eligible?).to eq(local)
        expect(result.reason).to eq(local ? nil : :provider_materializer_missing)
      end
    end
  end

  it "rejects retired host credentials even on a local backend" do
    %w[claude codex gemini copilot].each do |key|
      source = Runners::SubscriptionAuthEligibility::AuthSource.new(runner_key: key, auth_mode: :host_forwarded)
      result = described_class.call(backend: backend, auth_source: source)
      expect(result).to be_ineligible
      expect(result.reason).to eq(:managed_auth_missing)
      expect(result.message).to include("Runner Logins")
    end
  end

  it "does not substitute API billing for a missing Codex subscription login" do
    runner = create(:runner, user: user, runner_key: "codex", auth_type: "subscription")
    resolver = Containers::ResolveHostForRun.new(project: project, runner: runner, account: account)
    expect(resolver.send(:subscription_auth_source_for, runner).auth_mode).to eq(:none)
  end

  it "reports missing managed Claude credentials without invoking the host CLI" do
    create(:runner, user: user, runner_key: "claude", auth_type: "subscription")
    expect(Open3).not_to receive(:popen3)
    result = Runners::AuthHealth.call(account: account, use_cache: false).first
    expect(result).to be_invalid
    expect(result.source).to eq(:none)
    expect(result.error).to include("Runner Logins")
  end
end
