# frozen_string_literal: true

require "rails_helper"

RSpec.describe Github::ReviewBotInstallationToken do
  let(:repo_full_name) { "acme/widgets" }
  let(:service) { described_class.new(repo_full_name: repo_full_name) }
  let(:private_key) { OpenSSL::PKey::RSA.generate(2048).to_pem }

  # @spec REVIEW-VERIFY-012
  describe "reviewer identity" do
    let(:credentials) { Rails.application.credentials }

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("PAID_CODE_REVIEWER_APP_ID").and_return(nil)
      allow(ENV).to receive(:[]).with("PAID_CODE_REVIEWER_APP_SLUG").and_return(nil)
      allow(credentials).to receive(:dig).and_call_original
      allow(credentials).to receive(:dig).with(:"paid-code-reviewer-app-id").and_return(123)
      allow(credentials).to receive(:dig).with(:"paid-code-reviewer-app-slug").and_return("custom-reviewer")
    end

    it "uses the credentials for the app ID and both login forms" do
      expect(described_class.app_id).to eq("123")
      expect(described_class.bot_logins).to eq(%w[custom-reviewer custom-reviewer[bot]])
    end

    it "prefers the environment ID over the credentials" do
      allow(ENV).to receive(:[]).with("PAID_CODE_REVIEWER_APP_ID").and_return("456")
      expect(described_class.app_id).to eq("456")
    end

    it "prefers the environment slug over the credentials" do
      allow(ENV).to receive(:[]).with("PAID_CODE_REVIEWER_APP_SLUG").and_return("env-reviewer")

      expect(described_class.slug).to eq("env-reviewer")
      expect(described_class.bot_logins).to eq(%w[env-reviewer env-reviewer[bot]])
    end

    it "keeps the original defaults for missing or blank credentials" do
      allow(credentials).to receive(:dig).with(:"paid-code-reviewer-app-id").and_return(nil)
      allow(credentials).to receive(:dig).with(:"paid-code-reviewer-app-slug").and_return("")
      expect(described_class.app_id).to eq("3340381")
      expect(described_class.bot_logins).to eq(%w[paid-code-reviewer paid-code-reviewer[bot]])
    end
  end

  describe ".configured?" do
    it "returns true when app id and private key are present and parseable" do
      allow(described_class).to receive_messages(
        app_id: "3340381",
        private_key: private_key
      )

      expect(described_class.configured?).to be true
    end

    it "returns false when the private key is missing" do
      allow(described_class).to receive_messages(
        app_id: "3340381",
        private_key: nil
      )

      expect(described_class.configured?).to be false
    end

    it "returns false when the private key is present but not a valid RSA PEM" do
      # e.g. an OpenSSH-format key — passes a presence check but fails at runtime
      openssh_key = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXk=\n-----END OPENSSH PRIVATE KEY-----\n"
      allow(described_class).to receive_messages(
        app_id: "3340381",
        private_key: openssh_key
      )

      expect(described_class.configured?).to be false
    end

    it "re-validates after the key value changes (no process restart needed)" do
      allow(described_class).to receive(:app_id).and_return("3340381")
      allow(described_class).to receive(:private_key).and_return("not a key")
      expect(described_class.configured?).to be false

      allow(described_class).to receive(:private_key).and_return(private_key)
      expect(described_class.configured?).to be true
    end
  end

  describe "#fetch" do
    before do
      allow(described_class).to receive_messages(
        private_key: private_key,
        app_id: "3340381",
        configured?: true
      )
    end

    it "fetches an installation token for the repository" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/installation")
        .with(headers: { "Accept" => "application/vnd.github+json", "Authorization" => /^Bearer / })
        .to_return(status: 200, body: { id: 77 }.to_json, headers: { "Content-Type" => "application/json" })

      stub_request(:post, "https://api.github.com/app/installations/77/access_tokens")
        .with(headers: { "Accept" => "application/vnd.github+json", "Authorization" => /^Bearer / })
        .to_return(status: 201, body: { token: "ghs_installation_token" }.to_json,
          headers: { "Content-Type" => "application/json" })

      expect(service.fetch).to eq("ghs_installation_token")
    end

    # @spec REVIEW-VERIFY-012
    it "rejects a mismatched reviewer identity before minting a token" do
      allow(described_class).to receive(:configured_slug).and_return("paid-code-reviewer")
      stub_request(:get, "https://api.github.com/repos/acme/widgets/installation")
        .to_return(status: 200, body: { id: 77, app_slug: "different-reviewer" }.to_json,
          headers: { "Content-Type" => "application/json" })
      expect { service.fetch }.to raise_error(described_class::ConfigurationError, /slug/)
      expect(WebMock).not_to have_requested(:post, "https://api.github.com/app/installations/77/access_tokens")
    end

    it "accepts a custom App identity without a configured slug" do
      allow(described_class).to receive(:configured_slug).and_return(nil)
      stub_request(:get, "https://api.github.com/repos/acme/widgets/installation")
        .to_return(status: 200, body: { id: 77, app_slug: "custom-reviewer" }.to_json,
          headers: { "Content-Type" => "application/json" })
      stub_request(:post, "https://api.github.com/app/installations/77/access_tokens")
        .to_return(status: 201, body: { token: "ghs_installation_token" }.to_json,
          headers: { "Content-Type" => "application/json" })

      expect(service.fetch).to eq("ghs_installation_token")
    end

    it "raises a configuration error when the app is not configured" do
      allow(described_class).to receive(:configured?).and_return(false)

      expect { service.fetch }
        .to raise_error(described_class::ConfigurationError, /not configured/)
    end

    it "wraps transport failures during installation lookup in the service error type" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/installation")
        .to_timeout

      expect { service.installation_id }
        .to raise_error(described_class::Error, /request failed/)
    end

    it "wraps transport failures during token creation in the service error type" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/installation")
        .to_return(status: 200, body: { id: 77 }.to_json, headers: { "Content-Type" => "application/json" })

      stub_request(:post, "https://api.github.com/app/installations/77/access_tokens")
        .to_timeout

      expect { service.fetch }
        .to raise_error(described_class::Error, /request failed/)
    end

    it "raises NotInstalledError when the app is not installed on the repo" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/installation")
        .to_return(status: 404, body: { message: "Not Found" }.to_json,
          headers: { "Content-Type" => "application/json" })

      expect { service.installation_id }
        .to raise_error(described_class::NotInstalledError, /not installed/)
    end

    it "raises a generic error (not NotInstalledError) for non-404 failures" do
      stub_request(:get, "https://api.github.com/repos/acme/widgets/installation")
        .to_return(status: 403, body: { message: "Forbidden" }.to_json,
          headers: { "Content-Type" => "application/json" })

      expect { service.installation_id }
        .to raise_error(described_class::ResponseError, /status 403/)
    end
  end
end
