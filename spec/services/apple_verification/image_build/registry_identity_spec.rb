# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppleVerification::ImageBuild::RegistryIdentity do # @spec APPLE-IMAGE-007
  let(:digest) { "sha256:#{'a' * 64}" }
  let(:transport) do
    Class.new do
      def initialize(responses)
        @responses = responses
      end

      def get(uri:, headers:)
        @responses.fetch(uri.to_s) do
          raise "unexpected request: #{uri} #{headers}"
        end
      end
    end.new(responses)
  end
  let(:responses) do
    {
      "https://ghcr.io/token?scope=repository:viamin/apple-workers:pull&service=ghcr.io" =>
        described_class::Response.new(status: 200, headers: {}, body: { "token" => "pull-token" }.to_json),
      "https://ghcr.io/v2/viamin/apple-workers/manifests/macos-worker-27.2" =>
        described_class::Response.new(status: 200, headers: { "docker-content-digest" => digest }, body: "{}")
    }
  end

  it "resolves the registry artifact identity" do
    identity = described_class.call(reference: "ghcr.io/viamin/apple-workers", tag: "macos-worker-27.2", transport: transport)

    expect(identity.digest).to eq(digest)
    expect(identity.reference).to eq("ghcr.io/viamin/apple-workers")
    expect(identity.tag).to eq("macos-worker-27.2")
  end

  it "refuses a registry that does not return an immutable digest" do
    responses["https://ghcr.io/v2/viamin/apple-workers/manifests/macos-worker-27.2"] =
      described_class::Response.new(status: 200, headers: {}, body: "{}")

    expect {
      described_class.call(reference: "ghcr.io/viamin/apple-workers", tag: "macos-worker-27.2", transport: transport)
    }.to raise_error(described_class::RegistryError, /immutable sha256 digest/)
  end

  it "refuses an artifact the registry does not serve" do
    responses["https://ghcr.io/v2/viamin/apple-workers/manifests/macos-worker-27.2"] =
      described_class::Response.new(status: 404, headers: {}, body: "{}")

    expect {
      described_class.call(reference: "ghcr.io/viamin/apple-workers", tag: "macos-worker-27.2", transport: transport)
    }.to raise_error(described_class::RegistryError, /immutable sha256 digest/)
  end
end
