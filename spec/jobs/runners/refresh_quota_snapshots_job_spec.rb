# frozen_string_literal: true

require "rails_helper"

RSpec.describe Runners::RefreshQuotaSnapshotsJob do
  describe "#perform" do
    # @spec RUNNER-PROVISIONING-002
    it "refreshes quota snapshots once for each user with a runner enabled for agent runs" do
      subscription_user = create(:user)
      create(:runner, user: subscription_user, runner_key: "claude", auth_type: "subscription")

      api_key_user = create(:user)
      api_key = create(:provider_api_key, user: api_key_user, api_service_type: "openai")
      create(:runner, :api_key, user: api_key_user, runner_key: "codex", provider_api_key: api_key)

      user_without_agent_run_runner = create(:user)

      allow(Runners::RefreshQuotaSnapshots).to receive(:call)

      described_class.perform_now

      expect(Runners::RefreshQuotaSnapshots).to have_received(:call).with(user: subscription_user).once
      expect(Runners::RefreshQuotaSnapshots).to have_received(:call).with(user: api_key_user).once
      expect(Runners::RefreshQuotaSnapshots).not_to have_received(:call).with(user: user_without_agent_run_runner)
    end

    it "uses the maintenance queue" do
      expect(described_class.new.queue_name).to eq("within_30_seconds")
    end
  end
end
