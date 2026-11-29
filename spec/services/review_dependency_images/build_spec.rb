# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::Build do # @spec CONTAINER-RUNTIME-056 CONTAINER-RUNTIME-057
  let(:project) { create(:project) }
  let(:record) { create(:review_dependency_build, project: project) }
  let(:backend) { Containers::Backends::LocalDocker.new }
  let(:container) { instance_double(Docker::Container, id: "owned-build-container") }
  let(:image) { instance_double(Docker::Image, id: "sha256:#{'a' * 64}") }

  before do
    FeatureFlags.enable!(:prepared_review_dependencies, project: project)
    allow(backend).to receive_messages(
      system_info: { "MemTotal" => 32.gigabytes, "NCPU" => 8, "PaidHostMemAvailable" => 16.gigabytes },
      list_containers: [], get_network: instance_double(Docker::Network), create_container: container, start_container: nil,
      exec_in_container: [ "complete", "", 0 ], commit_container: image, delete_container: nil
    )
    allow(backend).to receive(:backing_storage_observation) { { scope: "verified", available_bytes: 20.gigabytes, observed_at: Time.current } }
    allow(backend).to receive(:get_container).and_raise(Docker::Error::NotFoundError.new("gone"))
  end

  it "binds the approved resource limits to the recipe identity" do
    original = described_class.recipe_digest
    stub_const("ReviewDependencyBuild::LIMITS", ReviewDependencyBuild::LIMITS.merge("timeout_seconds" => 901))
    expect(described_class.recipe_digest).not_to eq(original)
  end

  it "never repeats a terminal attempt" do
    record.update!(status: "failed")
    expect(described_class.call(build: record, backend: backend)).to eq(record)
    expect(backend).not_to have_received(:create_container)
  end

  it "builds once with finite isolation limits and verifies owned cleanup" do
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("succeeded"), record.receipt.inspect
    expect(record.receipt).to include("cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => image.id)
    expect(backend).to have_received(:create_container).with(hash_including("Image" => record.base_image, "HostConfig" => hash_including("Memory" => 2.gigabytes, "CpuQuota" => 100_000, "PidsLimit" => 128)), deadline: a_value <= 900)
    expect(backend).to have_received(:delete_container).with(container, force: true, deadline: 10)
    expect(backend).to have_received(:exec_in_container).with(container, anything, hash_including(user: "1001:1001", wait: a_value > 60, "Env" => array_including("BUNDLE_PATH=/tmp/bundle"), deadline: a_value <= 900))
  end

  it "retains failure and never commits after a nonzero install result" do
    allow(backend).to receive(:exec_in_container).and_return([ "", "failure", 1 ])
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("failed")
    expect(record.receipt).to include("last_exit_code" => 1, "cleanup_verified" => true)
    expect(backend).not_to have_received(:commit_container)
    described_class.call(build: record, backend: backend)
    expect(backend).to have_received(:create_container).once
  end

  it "retains bounded diagnostics through the existing secret scrubber" do
    secret = "ghp_" + "a" * 36
    allow(backend).to receive(:exec_in_container).and_return([ "package error #{secret}", "", 1 ])
    described_class.call(build: record, backend: backend)
    expect(record.receipt.to_json).not_to include(secret)
    expect(record.receipt.fetch("phases").first.fetch("output_tail")).to include("REDACTED")
  end

  it "terminates owned work after a transport timeout" do
    allow(backend).to receive(:exec_in_container).and_raise(Docker::Error::TimeoutError.new("deadline"))
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("failed")
    expect(backend).to have_received(:delete_container).with(container, force: true, deadline: 10)
  end

  it "does not accept an artifact when cleanup fails" do
    allow(backend).to receive(:delete_container).and_raise(Docker::Error::ServerError.new("cleanup unavailable"))
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("failed")
    expect(record.receipt["cleanup_verified"]).to be(false)
  end

  it "records failure while propagating interruption" do
    allow(backend).to receive(:exec_in_container).and_raise(Interrupt)
    expect { described_class.call(build: record, backend: backend) }.to raise_error(Interrupt)
    expect(record.reload.status).to eq("failed")
  end

  it "retains an unknown cleanup outcome after an indeterminate create" do
    allow(backend).to receive(:create_container).and_raise(Docker::Error::TimeoutError.new("create deadline"))
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("failed")
    expect(record.receipt["cleanup_verified"]).to be(false)
    expect(record.receipt["container_name"]).to start_with("paid-review-dependencies-#{record.id}-")
  end

  it "defers unknown storage before creating a container" do
    allow(backend).to receive(:backing_storage_observation).and_return({ reason: "unverified" })
    described_class.call(build: record, backend: backend)
    expect(record.reload.status).to eq("deferred")
    expect(backend).not_to have_received(:create_container)
  end
end
