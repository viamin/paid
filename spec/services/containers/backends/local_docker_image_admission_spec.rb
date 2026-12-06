# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::Backends::LocalDocker do
  let(:backend) { described_class.new }
  let(:image_build) do
    create(:review_dependency_build, container_id: "owned-image-container",
      receipt: { "limits" => ReviewDependencyBuild::LIMITS, "container_name" => "owned-image-build",
        "ownership_token" => "a" * 32 })
  end
  let(:labels) do
    { "dev.paid.review-dependency-build" => image_build.id.to_s,
      "dev.paid.review-dependency-owner" => image_build.receipt.fetch("ownership_token") }
  end
  let(:container) do
    instance_double(Docker::Container, id: image_build.container_id,
      info: { "Name" => "/owned-image-build", "Config" => { "Labels" => labels } })
  end
  let(:config) { { "Image" => image_build.base_image, "name" => "owned-image-build", "Labels" => labels } }

  before do
    create(:execution_reservation, review_dependency_build: image_build)
    allow(Docker::Container).to receive(:create).and_return(container)
    allow(container).to receive(:start)
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-010
  it "rejects a converted image create at the SDK boundary without a permit" do
    expect { backend.create_container(config) }.to raise_error(ArgumentError, /permit/i)

    expect(Docker::Container).not_to have_received(:create)
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-010
  it "rejects a converted image start at the SDK boundary without a permit" do
    expect { backend.start_container(container) }.to raise_error(ArgumentError, /permit/i)

    expect(container).not_to have_received(:start)
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-010
  it "does not treat an owner label string as provisioning authority" do
    expect do
      backend.create_container(config, execution_permit: image_build.receipt.fetch("ownership_token"))
    end.to raise_error(ArgumentError, /permit/i)

    expect(Docker::Container).not_to have_received(:create)
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-010
  it "does not confuse inherited image labels with the original build container" do
    review_container = instance_double(Docker::Container, id: "different-review-container",
      info: { "Name" => "/paid-review-agent", "Config" => { "Labels" => labels } })
    allow(review_container).to receive(:start)

    backend.start_container(review_container)

    expect(review_container).to have_received(:start).once
  end
end
