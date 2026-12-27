# frozen_string_literal: true

require "rails_helper"

RSpec.describe ExecutionAdmission::CancelImage do
  let(:image_build) do
    create(:review_dependency_build, status: "running", started_at: 10.seconds.ago,
      container_id: "running-owned-image", receipt: { "limits" => ReviewDependencyBuild::LIMITS,
        "attempt_consumed" => true, "ownership_token" => "a" * 32,
        "container_name" => "running-owned-image-name" })
  end
  let(:reservation) do
    create(:execution_reservation, review_dependency_build: image_build,
      requested_at: image_build.started_at - 1.second,
      request_expires_at: image_build.started_at + 59.minutes)
  end
  let(:backend) { Containers::Backends::LocalDocker.new }
  let(:container) do
    instance_double(Docker::Container, info: { "Config" => { "Labels" => {
      "dev.paid.review-dependency-build" => image_build.id.to_s,
      "dev.paid.review-dependency-owner" => image_build.receipt.fetch("ownership_token")
    } } })
  end

  before do
    reservation.update!(state: "waiting")
    reservation.update!(state: "admitted", admitted_at: image_build.started_at, dispatch_job_id: SecureRandom.uuid)
    reservation.update!(state: "running", started_at: image_build.started_at,
      execution_deadline_at: image_build.started_at + 2700.seconds)
    allow(Containers).to receive(:backend_for).with(image_build.container_host).and_return(backend)
    allow(backend).to receive(:delete_container)
    observed = false
    allow(backend).to receive(:get_container).with(image_build.container_id) do
      raise Docker::Error::NotFoundError, "gone" if observed

      observed = true
      container
    end
  end

  # @spec EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-008
  it "cancels a live owned image before its deadline without renewing execution" do
    original_deadline = reservation.reload.execution_deadline_at

    described_class.call(build: image_build, user: image_build.user)

    expect(reservation.reload.state).to eq("cancelled")
    expect(reservation.execution_deadline_at).to eq(original_deadline)
    expect(reservation.cleanup_verified_at).to be_present
    expect(image_build.reload.receipt).to include("cleanup_verified" => true, "failure" => "operator_cancelled")
    expect(backend).to have_received(:delete_container).with(container, force: true, deadline: 10).once
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
  it "keeps ownership and capacity charged when cancellation cleanup fails" do
    allow(backend).to receive(:delete_container).and_raise(Docker::Error::ServerError, "unavailable")

    expect do
      described_class.call(build: image_build, user: image_build.user)
    end.to raise_error(Docker::Error::ServerError)

    expect(reservation.reload.state).to eq("cleanup_pending")
    expect(reservation.cleanup_verified_at).to be_nil
    expect(ReviewDependencyBuild.active).to include(image_build)
  end

  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
  it "does not delete a container with different ownership labels" do
    allow(container).to receive(:info).and_return({ "Config" => { "Labels" => {} } })

    expect do
      described_class.call(build: image_build, user: image_build.user)
    end.to raise_error(ArgumentError, /label mismatch/i)

    expect(reservation.reload.state).to eq("cleanup_pending")
    expect(backend).not_to have_received(:delete_container)
    expect(ReviewDependencyBuild.active).to include(image_build)
  end
end
