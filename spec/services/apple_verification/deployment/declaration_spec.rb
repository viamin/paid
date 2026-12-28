# frozen_string_literal: true

require "rails_helper"

# @spec APPLE-SETUP-008
RSpec.describe AppleVerification::Deployment::Declaration do
  let(:attributes) do
    {
      "version" => 1,
      "service_identity" => "paid-apple-worker",
      "image_digest" => "sha256:#{'a' * 64}",
      "guest_executor" => {
        "endpoint" => "https://guest-executor.internal/v1",
        "version" => "2026.12.0",
        "protocol_version" => AppleVerification::GuestProtocol::VERSION
      },
      "secret_references" => {
        "host_service_token" => "secret://paid/apple-worker/host-service-token",
        "guest_executor_token" => "secret://paid/apple-worker/guest-executor-token"
      },
      "storage_root" => "/var/lib/paid/apple-worker",
      "capacity" => { "cpu_cores" => 4, "memory_mib" => 8192, "max_active_vms" => 1 },
      "network" => { "proxy_relay" => "paid-egress" }
    }
  end

  it "accepts only the portable deployment facts required for a host and guest executor" do
    declaration = described_class.new(attributes)

    expect(declaration.image_digest).to eq(attributes.fetch("image_digest"))
    expect(declaration.readiness).to eq(
      "image_digest" => attributes.fetch("image_digest"),
      "guest_executor_version" => "2026.12.0",
      "guest_protocol_version" => AppleVerification::GuestProtocol::VERSION
    )
  end

  it "rejects credentials, host access, and arbitrary execution fields" do
    invalid = attributes.merge(
      "host_service_token" => "literal-token",
      "storage_root" => "/Users/operator/paid",
      "mounts" => [ "/Users/operator" ],
      "clipboard" => true,
      "command" => "tart prune"
    )

    expect { described_class.new(invalid) }
      .to raise_error(AppleVerification::Deployment::Declaration::InvalidDeclarationError, /unsupported fields/)
  end

  it "rejects a storage root that traverses outside managed storage" do
    invalid = attributes.merge("storage_root" => "/var/lib/paid/../../../Users/operator")

    expect { described_class.new(invalid) }
      .to raise_error(AppleVerification::Deployment::Declaration::InvalidDeclarationError, /storage root/)
  end

  it "rejects a relative storage root regardless of the process working directory" do
    invalid = attributes.merge("storage_root" => "apple-worker")

    expect { described_class.new(invalid) }
      .to raise_error(AppleVerification::Deployment::Declaration::InvalidDeclarationError, /storage root/)
  end

  it "rejects an endpoint, protocol, or secret reference that cannot establish the declared boundary" do
    invalid = attributes.deep_merge(
      "guest_executor" => { "endpoint" => "http://guest-executor.internal", "protocol_version" => 2 },
      "secret_references" => { "host_service_token" => "host-token" }
    )

    expect { described_class.new(invalid) }
      .to raise_error(AppleVerification::Deployment::Declaration::InvalidDeclarationError, /guest executor endpoint/)
  end
end
