# frozen_string_literal: true

require "rails_helper"

# @spec APPLE-WORKER-008
# @spec APPLE-WORKER-009
# @spec APPLE-WORKER-010
RSpec.describe AppleVerification::HostService do
  let(:provider) { instance_double(AppleVerification::TartProvider) }
  let(:service) do
    described_class.new(
      provider:, token: "host-token", approved_images: [ "paid-macos-26.0" ],
      deployment: AppleVerification::Deployment::Declaration.new(deployment_attributes)
    )
  end

  it "authenticates and dispatches only the versioned lifecycle vocabulary" do
    allow(provider).to receive(:readiness).and_return({ "cpu" => { "available_cores" => 4 } })

    result = service.call(version: "v1", operation: "readiness", payload: {}, token: "host-token")

    expect(result).to include("cpu" => { "available_cores" => 4 })
    expect { service.call(version: "v2", operation: "exec", payload: {}, token: "host-token") }
      .to raise_error(AppleVerification::HostService::UnsupportedRequestError)
    expect { service.call(version: "v1", operation: "readiness", payload: {}, token: "wrong") }
      .to raise_error(AppleVerification::HostService::AuthenticationError)
  end

  # @spec APPLE-SETUP-009
  it "reports the reviewed deployment facts and admission state in readiness" do
    declaration = AppleVerification::Deployment::Declaration.new(
      "version" => 1, "service_identity" => "paid-apple-worker", "image_digest" => "sha256:#{'a' * 64}",
      "guest_executor" => { "endpoint" => "https://guest-executor.internal/v1", "version" => "2026.12.0", "protocol_version" => 1 },
      "secret_references" => { "host_service_token" => "secret://paid/host", "guest_executor_token" => "secret://paid/guest" },
      "storage_root" => "/var/lib/paid/apple-worker", "capacity" => { "cpu_cores" => 4, "memory_mib" => 8192, "max_active_vms" => 1 },
      "network" => { "proxy_relay" => "paid-egress" }
    )
    service = described_class.new(provider:, token: "host-token", approved_images: [], deployment: declaration, admission: "draining")
    allow(provider).to receive(:readiness).and_return({ "network" => { "proxy_relay" => "paid-egress" } })

    readiness = service.call(version: "v1", operation: "readiness", payload: {}, token: "host-token")

    expect(readiness).to include("admission" => "draining", "deployment" => declaration.readiness)
  end

  # @spec APPLE-WORKER-008
  it "refuses lifecycle traffic without a deployment declaration" do
    allow(provider).to receive(:clone)
    undeployed_service = described_class.new(provider:, token: "host-token", approved_images: [ "paid-macos-26.0" ])

    expect {
      undeployed_service.call(
        version: "v1", operation: "clone",
        payload: { "request_id" => "request-1", "image_id" => "paid-macos-26.0", "ownership_tags" => reconciliation_ownership_tags },
        token: "host-token"
      )
    }.to raise_error(AppleVerification::HostService::DeploymentUnavailableError, /deployment declaration/)

    expect(provider).not_to have_received(:clone)
  end

  # @spec APPLE-WORKER-008
  it "refuses new work while admission is draining" do
    allow(provider).to receive(:clone)
    deployment = AppleVerification::Deployment::Declaration.new(deployment_attributes)
    draining_service = described_class.new(
      provider:, token: "host-token", approved_images: [ "paid-macos-26.0" ], deployment:, admission: "draining"
    )

    expect {
      draining_service.call(
        version: "v1", operation: "clone",
        payload: { "request_id" => "request-1", "image_id" => "paid-macos-26.0", "ownership_tags" => reconciliation_ownership_tags },
        token: "host-token"
      )
    }.to raise_error(AppleVerification::HostService::AdmissionClosedError, /admission is draining/)

    expect(provider).not_to have_received(:clone)
  end

  it "rejects executable text, paths, mounts, and unapproved images before provider work" do
    allow(provider).to receive(:clone)
    bad_payloads = [
      { "command" => "rm -rf /" },
      { "repository_path" => "/workspace/customer" },
      { "host_mounts" => [ "/Users/operator" ] },
      { "image_id" => "unapproved-image" }
    ]

    bad_payloads.each do |payload|
      expect {
        service.call(version: "v1", operation: "clone", payload:, token: "host-token")
      }.to raise_error(AppleVerification::HostService::UnsafeRequestError)
    end

    expect(provider).not_to have_received(:clone)
  end

  it "passes approved clone fields with reconciliation ownership to the provider" do
    allow(provider).to receive(:clone).and_return({ "vm_id" => "paid-vm-1" })
    ownership_tags = reconciliation_ownership_tags

    result = service.call(
      version: "v1", operation: "clone",
      payload: { "request_id" => "request-1", "image_id" => "paid-macos-26.0", "ownership_tags" => ownership_tags },
      token: "host-token"
    )

    expect(result).to eq("vm_id" => "paid-vm-1")
    expect(provider).to have_received(:clone).with(
      request_id: "request-1", image_id: "paid-macos-26.0", ownership_tags: ownership_tags
    )
  end

  it "rejects clone ownership tags outside the Paid reconciliation boundary" do
    allow(provider).to receive(:clone)

    expect {
      service.call(
        version: "v1", operation: "clone",
        payload: { "request_id" => "request-1", "image_id" => "paid-macos-26.0", "ownership_tags" => { "paid.run_id" => "7" } },
        token: "host-token"
      )
    }.to raise_error(AppleVerification::HostService::UnsafeRequestError, "Host clone must use the Paid reconciliation tag set")

    expect(provider).not_to have_received(:clone)
  end

  it "rejects clone ownership tags without the Apple VM resource marker" do
    allow(provider).to receive(:clone)

    expect {
      service.call(
        version: "v1", operation: "clone",
        payload: {
          "request_id" => "request-1", "image_id" => "paid-macos-26.0",
          "ownership_tags" => reconciliation_ownership_tags.except("paid.resource")
        }, token: "host-token"
      )
    }.to raise_error(AppleVerification::HostService::UnsafeRequestError, "Host clone must use the Paid reconciliation tag set")

    expect(provider).not_to have_received(:clone)
  end

  it "rejects clone ownership tags for a different resource" do
    allow(provider).to receive(:clone)

    expect {
      service.call(
        version: "v1", operation: "clone",
        payload: {
          "request_id" => "request-1", "image_id" => "paid-macos-26.0",
          "ownership_tags" => reconciliation_ownership_tags.merge("paid.resource" => "container")
        }, token: "host-token"
      )
    }.to raise_error(AppleVerification::HostService::UnsafeRequestError, "Host clone must use the Paid reconciliation tag set")

    expect(provider).not_to have_received(:clone)
  end

  it "limits inventory to the Paid reconciliation tag set" do
    allow(provider).to receive(:inventory).and_return([])
    reconciliation_tags = reconciliation_ownership_tags.transform_values { nil }

    result = service.call(
      version: "v1", operation: "inventory",
      payload: { "ownership_tags" => reconciliation_tags }, token: "host-token"
    )

    expect(result).to eq([])
    expect(provider).to have_received(:inventory).with(ownership_tags: reconciliation_tags)
  end

  it "rejects inventory filters outside the Paid reconciliation boundary" do
    allow(provider).to receive(:inventory)
    invalid_filters = [ {}, { "owner" => "other-workload" }, { "paid.run_id" => "7" } ]

    invalid_filters.each do |ownership_tags|
      expect {
        service.call(
          version: "v1", operation: "inventory",
          payload: { "ownership_tags" => ownership_tags }, token: "host-token"
        )
      }.to raise_error(AppleVerification::HostService::UnsafeRequestError)
    end

    expect(provider).not_to have_received(:inventory)
  end

  def reconciliation_ownership_tags
    {
      "paid.account_id" => "1",
      "paid.project_id" => "2",
      "paid.run_id" => "7",
      "paid.created_at" => "2026-09-20T00:00:00Z",
      "paid.resource" => "apple_vm"
    }
  end

  def deployment_attributes
    {
      "version" => 1, "service_identity" => "paid-apple-worker", "image_digest" => "sha256:#{'a' * 64}",
      "guest_executor" => { "endpoint" => "https://guest-executor.internal/v1", "version" => "2026.12.0", "protocol_version" => 1 },
      "secret_references" => { "host_service_token" => "secret://paid/host", "guest_executor_token" => "secret://paid/guest" },
      "storage_root" => "/var/lib/paid/apple-worker", "capacity" => { "cpu_cores" => 4, "memory_mib" => 8192, "max_active_vms" => 1 },
      "network" => { "proxy_relay" => "paid-egress" }
    }
  end
end
