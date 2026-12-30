# frozen_string_literal: true

require "rails_helper"

RSpec.describe Runners::AuthHealth do # @spec SUBSCRIPTION-RUNNER-AUTH-023
  let(:account) { create(:account) }
  let(:user) { create(:user, account: account, name: "Runner Owner") }
  let!(:runner) { create(:runner, user:, runner_key: "claude", auth_type: "subscription") }

  around do |example|
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rails.cache = original_cache
  end

  def credential(**attributes)
    create(:runner_credential, account: account, created_by: user, runner_key: "claude",
      auth_kind: "oauth_token", token: "sk-ant-oat01-managed-test", **attributes)
  end

  def health(**options)
    described_class.call(account: account, **options).first
  end

  it "returns no health rows when the account has no supported subscription runners" do
    runner.update_column(:discarded_at, Time.current)
    expect(described_class.call(account: account)).to eq([])
  end

  it "reports a managed credential without inspecting the host CLI" do
    credential(expires_at: 3.days.from_now)
    expect(Open3).not_to receive(:popen3)

    expect(health).to have_attributes(valid: true, source: :managed_token, owner_name: "Runner Owner", error: nil)
  end

  it "requires Runner Logins when no managed credential exists" do
    expect(health).to have_attributes(valid: false, source: :none, error: include("Runner Logins"))
  end

  it "requires reconnection for expired and revoked credentials" do
    token = credential(expires_at: 1.hour.ago)
    expect(health(use_cache: false)).to be_invalid
    token.update!(expires_at: 1.day.from_now, revoked_at: Time.current)
    expect(health(use_cache: false)).to be_invalid
    expect(health.error).to include("Reconnect")
  end

  it "selects an older usable connection ahead of newer expired or revoked records" do
    usable = credential(expires_at: 3.days.from_now)
    credential(expires_at: 1.hour.ago)
    credential(expires_at: 1.day.from_now, revoked_at: Time.current)

    expect(health).to have_attributes(valid: true, expires_at: usable.expires_at)
  end

  it "does not use another account's credential" do
    create(:runner_credential, runner_key: "claude", expires_at: 3.days.from_now)
    expect(health).to be_invalid
  end

  it "caches per account and supports a fresh check after reconnecting" do
    expect(health).to be_invalid
    credential(expires_at: 3.days.from_now)
    expect(health).to be_invalid
    expect(health(use_cache: false)).not_to be_invalid
  end

  it "labels expiring and invalid connections" do
    credential(expires_at: 2.hours.from_now)
    expect(health.status_label).to eq("Expiring Soon")
    expect(described_class::Result.new(valid: false).status_label).to eq("Invalid")
  end
end
