# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClaudeAuthHealthCheckJob do
  def auth_health_result(valid:, expires_at:, error:)
    Runners::AuthHealth::Result.new(
      runner: "Claude",
      runner_key: "claude",
      owner_name: "Runner Owner",
      owner_email: "owner@example.com",
      valid: valid,
      expires_at: expires_at,
      source: :host_forwarded,
      error: error
    )
  end

  def completed_log_payload
    hash_including(
      message: "claude_auth.health_check.completed",
      accounts_checked: 1,
      runners_checked: 2,
      invalid_runners: 1,
      expiring_runners: 1,
      accounts_errored: 0
    )
  end

  describe "#perform" do
    it "logs aggregate auth-health counts for configured accounts" do
      target_account = create(:account)
      create(:account)
      health = [
        auth_health_result(valid: false, expires_at: 2.hours.ago, error: "Session expired"),
        auth_health_result(valid: true, expires_at: 2.hours.from_now, error: nil)
      ]

      allow(Runners::AuthHealth).to receive(:call) do |account:, **|
        account.id == target_account.id ? health : []
      end
      allow(Rails.logger).to receive(:info)

      described_class.perform_now

      expect(Runners::AuthHealth).to have_received(:call).with(
        account: target_account
      )
      expect(Rails.logger).to have_received(:info).with(completed_log_payload)
    end

    it "checks each account without sharing authentication state" do
      create_list(:account, 2)
      allow(Runners::AuthHealth).to receive(:call).and_return([])

      described_class.perform_now

      Account.find_each do |account|
        expect(Runners::AuthHealth).to have_received(:call).with(account: account).once
      end
    end
  end
end
