# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClaudeCredentialKeepWarmJob do
  describe "#perform" do
    let(:mock_provision) { instance_double(Containers::Provision) }

    before do
      allow(Containers::Provision).to receive(:new).and_return(mock_provision)
      allow(Rails.logger).to receive(:info)
      allow(Rails.logger).to receive(:warn)
      allow(Rails.logger).to receive(:error)
    end

    context "when AgentHarness::Authentication does not support exchange_refresh_token" do
      before do
        allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?)
          .with(:claude)
          .and_return(false)
      end

      it "does not create a Provision instance" do
        described_class.perform_now
        expect(Containers::Provision).not_to have_received(:new)
      end

      it "logs the missing upstream API" do
        described_class.perform_now

        expect(Rails.logger).to have_received(:info).with(
          hash_including(message: "claude_credential.keep_warm.exchange_unsupported")
        )
      end
    end

    context "when exchange_refresh_token is available" do
      before do
        allow(AgentHarness::Authentication).to receive(:exchange_refresh_token_supported?)
          .with(:claude)
          .and_return(true)
      end

      context "with managed account credentials" do # @spec SUBSCRIPTION-RUNNER-AUTH-019
        it "continues after an unreadable record without logging its failure message", :unreadable_renewal_regression do
          account = create(:account)
          unreadable = create(:runner_credential, account:, runner_key: "claude", expires_at: 1.minute.ago)
          healthy = create(:runner_credential, account:, runner_key: "claude", expires_at: 1.minute.ago)
          seen = []
          warnings = []
          allow(Rails.logger).to receive(:warn) { |entry| warnings << entry }
          allow(Runners::ManagedCredentialLifecycle).to receive(:refresh_if_near_expiry!) do |credential, **|
            seen << credential.id
            raise ActiveRecord::Encryption::Errors::Decryption, "synthetic-secret-value" if credential.id == unreadable.id

            :refreshed
          end
          allow(mock_provision).to receive(:keep_warm_claude_credentials!)
            .and_return({ refreshed: false, reason: "no_subscription_auth" })

          described_class.perform_now

          expect(seen).to eq([ unreadable.id, healthy.id ])
          expect(warnings.to_json).not_to include("synthetic-secret-value")
          expect(mock_provision).to have_received(:keep_warm_claude_credentials!)
        end

        it "renews each account in its own tenant context without selecting revoked or long-lived records" do
          first_account = create(:account)
          second_account = create(:account)
          first = create(:runner_credential, account: first_account, runner_key: "claude", expires_at: 1.minute.ago)
          second = create(:runner_credential, account: second_account, runner_key: "claude", expires_at: 1.minute.ago)
          revoked = create(:runner_credential, account: first_account, runner_key: "claude", revoked_at: Time.current)
          long_lived = create(:runner_credential, account: first_account, runner_key: "claude", long_lived: true)
          seen = []
          allow(Runners::ManagedCredentialLifecycle).to receive(:refresh_if_near_expiry!) do |credential, runner_key:|
            expect(Current.account.id).to eq(credential.account_id)
            expect(runner_key).to eq("claude")
            seen << credential.id
            :refreshed
          end
          allow(mock_provision).to receive(:keep_warm_claude_credentials!)
            .and_return({ refreshed: false, reason: "no_subscription_auth" })

          TenantContext.clear!

          described_class.perform_now

          expect(seen).to include(first.id, second.id)
          expect(seen).not_to include(revoked.id, long_lived.id)
        end
      end

      context "when no subscription auth is present" do
        before do
          allow(mock_provision).to receive(:keep_warm_claude_credentials!)
            .and_return({ refreshed: false, reason: "no_subscription_auth" })
        end

        it "logs no subscription auth" do
          described_class.perform_now

          expect(Rails.logger).to have_received(:info).with(
            hash_including(message: "claude_credential.keep_warm.no_subscription_auth")
          )
        end
      end

      context "when subscription auth is present but credential is not near expiry" do
        before do
          allow(mock_provision).to receive(:keep_warm_claude_credentials!)
            .and_return({ refreshed: false, reason: "not_near_expiry" })
        end

        it "logs not near expiry" do
          described_class.perform_now

          expect(Rails.logger).to have_received(:info).with(
            hash_including(message: "claude_credential.keep_warm.not_near_expiry")
          )
        end
      end

      context "when credential is near expiry" do
        before do
          allow(mock_provision).to receive(:keep_warm_claude_credentials!)
            .and_return({ refreshed: true, reason: "refreshed" })
        end

        it "calls keep_warm_claude_credentials! on a Provision instance" do
          described_class.perform_now

          expect(Containers::Provision).to have_received(:new).with(credential_maintenance: true)
          expect(mock_provision).to have_received(:keep_warm_claude_credentials!)
        end

        it "logs completion with refreshed: true" do
          described_class.perform_now

          expect(Rails.logger).to have_received(:info).with(
            hash_including(
              message: "claude_credential.keep_warm.refreshed",
              refreshed: true
            )
          )
        end
      end

      context "when refresh fails" do
        before do
          allow(mock_provision).to receive(:keep_warm_claude_credentials!)
            .and_return({ refreshed: false, reason: "refresh_failed" })
        end

        it "logs completion with refreshed: false" do
          described_class.perform_now

          expect(Rails.logger).to have_received(:info).with(
            hash_including(
              message: "claude_credential.keep_warm.refresh_failed",
              refreshed: false
            )
          )
        end
      end
    end
  end
end
