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
    instance_double(Docker::Container, id: "owned-image-container")
  end
  let(:config) { { "Image" => image_build.base_image, "name" => "owned-image-build", "Labels" => labels } }

  before do
    create(:execution_reservation, review_dependency_build: image_build)
    allow(Docker::Container).to receive(:create).and_return(container)
    allow(container).to receive(:json) { { "Name" => "/owned-image-build", "Config" => { "Labels" => labels } } }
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
  it "rejects an unpermitted start even when the create response has no labels" do
    allow(container).to receive(:info).and_return("Id" => container.id)

    expect { backend.start_container(container) }.to raise_error(ArgumentError, /permit/i)
    expect(container).not_to have_received(:start)
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-010
  it "does not start a container when fresh inspection fails" do
    allow(container).to receive(:json).and_raise(Docker::Error::NotFoundError)

    expect { backend.start_container(container) }.to raise_error(Docker::Error::NotFoundError)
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
      json: { "Name" => "/paid-review-agent", "Config" => { "Labels" => labels } })
    allow(review_container).to receive(:start)

    backend.start_container(review_container)

    expect(review_container).to have_received(:start).once
  end

  context "with a valid active permit" do
    let(:image_build) do
      project = create(:project)
      record = build(:review_dependency_build, project: project,
        user: create(:user, :owner, account: project.account),
        receipt: { "limits" => ReviewDependencyBuild::LIMITS, "attempt_consumed" => false })
      record.dependency_key = ReviewDependencyImages::Manifest.new(record.manifest).key
      record.tap(&:save!)
    end
    let(:permit) do
      reservation = image_build.current_execution_reservation
      reservation.update!(state: "waiting")
      reservation.update!(state: "admitted", admitted_at: Time.current, dispatch_job_id: "admitted-image-job")
      ExecutionAdmission::ImagePermit.for_delivery(build: image_build, reservation_id: reservation.id,
        generation: reservation.generation, job_id: reservation.dispatch_job_id)
    end
    let(:config) do
      { "Image" => image_build.base_image, "name" => "owned-image-build", "Labels" => labels,
       "User" => "0", "Env" => [ "HOME=/home/agent" ],
       "Cmd" => [ "ruby", "-e", "sleep [Float(ARGV.fetch(0)) - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max",
         (Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60).to_s ],
       "HostConfig" => { "NetworkMode" => NetworkPolicy.contract_for_policy(ExecutionRunners::NetworkingPolicy.explicit_internet).network,
        "Memory" => 3.gigabytes, "CpuPeriod" => 100_000, "CpuQuota" => 100_000, "PidsLimit" => 128,
        "SecurityOpt" => [ "no-new-privileges:true" ], "CapDrop" => [ "ALL" ],
        "CapAdd" => %w[CHOWN DAC_OVERRIDE FOWNER SETUID SETGID NET_ADMIN],
        "Sysctls" => { "net.ipv6.conf.all.disable_ipv6" => "1" } } }
    end

    before do
      allow(backend).to receive_messages(
        system_info: { "MemTotal" => 32.gigabytes, "NCPU" => 8, "PaidHostMemAvailable" => 16.gigabytes },
        list_containers: []
      )
      allow(backend).to receive(:backing_storage_observation) do
        { scope: "verified", available_bytes: 20.gigabytes, observed_at: Time.current }
      end
      FeatureFlags.enable!(:central_execution_admission, project: image_build.project)
      FeatureFlags.enable!(:prepared_review_dependency_builds, project: image_build.project)
      image_build.update!(receipt: image_build.receipt.merge("execution_identity" => image_build.execution_identity))
      permit.claim!(image_build, backend)
      image_build.update!(receipt: image_build.receipt.merge("container_name" => "owned-image-build", "attempt_consumed" => true))
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-010
    it "allows the approved profile through the real backend wrapper" do
      expect(backend.create_container(config, execution_permit: permit)).to eq(container)

      expect(Docker::Container).to have_received(:create).once
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-010
    it "inspects a newly created container before authorizing its start" do
      connection = Docker::Connection.new("http://local-docker.test", {})
      allow(Docker::Container).to receive(:create).and_call_original
      stub_request(:post, "http://local-docker.test/containers/create")
        .to_return(body: { "Id" => container.id, "Warnings" => [] }.to_json)
      fresh = Docker::Container.create({ "Image" => image_build.base_image }, connection)
      image_build.update!(container_id: fresh.id)
      inspected = { "Name" => "/owned-image-build", "Config" => { "Labels" => labels } }
      stub_request(:get, "http://local-docker.test/containers/#{fresh.id}/json")
        .to_return(body: inspected.to_json)
      start = stub_request(:post, "http://local-docker.test/containers/#{fresh.id}/start")
        .to_return(status: 204)

      backend.start_container(fresh, execution_permit: permit, deadline: 1)

      expect(start).to have_been_requested.once
      expect(fresh.info).not_to have_key("Config")
      expect(fresh.connection).to equal(connection)
    end

    # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-010
    it "does not enlarge a permit's memory envelope" do
      config.fetch("HostConfig")["Memory"] = 4.gigabytes

      expect { backend.create_container(config, execution_permit: permit) }
        .to raise_error(ArgumentError, /profile|envelope/i)
      expect(Docker::Container).not_to have_received(:create)
    end
  end
end
