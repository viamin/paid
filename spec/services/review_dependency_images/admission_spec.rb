# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::Admission do
  let(:owner) { create(:user, :owner) }
  let(:project) { create(:project, account: owner.account, created_by: owner, owner: "viamin", repo: "paid") }
  let(:backend) { Containers::Backends::LocalDocker.new }
  let(:client) { instance_double(GithubClient) }
  let(:revision) { "a" * 40 }
  let(:base) { instance_double(Docker::Image, id: "sha256:#{'b' * 64}", info: { "Architecture" => "arm64" }) }

  before do
    FeatureFlags.enable!(:automatic_prepared_review_dependencies, project: project)
    FeatureFlags.enable!(:prepared_review_dependency_builds, project: project)
    FeatureFlags.enable!(:central_execution_admission, project: project)
    allow(backend).to receive(:get_image).with(Containers::ImageResolver::BASE_IMAGE).and_return(base)
    allow(client).to receive(:file_content).with(project.full_name, path: "Gemfile", ref: revision).and_return("gemfile")
    allow(client).to receive(:file_content).with(project.full_name, path: "Gemfile.lock", ref: revision).and_return("lockfile")
    allow(client).to receive(:file_content).with(project.full_name, path: "bin/install-temporal-build-tools", ref: revision).and_raise(GithubClient::NotFoundError)
    allow(client).to receive(:contents).with(project.full_name, path: "vendor", ref: revision).and_return([])
  end

  def admit
    described_class.call(project: project, revision: revision, backend: backend, client: client)
  end

  def register_build
    build = ReviewDependencyBuild.find(admit.build_id)
    image = create(:agent_image, account: project.account, architecture: "arm64", provenance: { "review_dependencies" => build.manifest })
    build.update!(status: "succeeded", agent_image: image,
      receipt: build.receipt.merge("cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'d' * 64}"))
    allow(backend).to receive(:get_image).with(image.digest_reference).and_return(
      instance_double(Docker::Image, id: build.receipt.fetch("local_image_id"), info: { "Architecture" => "arm64" }))
    [ build, image ]
  end

  # @spec CONTAINER-RUNTIME-083
  it "joins one scheduler request for unchanged requirements without starting a review or build job" do
    first = admit
    expect(first).to be_waiting
    expect(admit.build_id).to eq(first.build_id)
    expect(ExecutionReservation.count).to eq(1)
    expect(AgentRun.count).to eq(0)
    expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
  end

  # @spec CONTAINER-RUNTIME-083
  it "requests a new environment after base image movement without renewing the old attempt" do
    old = ReviewDependencyBuild.find(admit.build_id)
    old.update!(status: "failed", receipt: old.receipt.merge("attempt_consumed" => true))
    allow(base).to receive(:id).and_return("sha256:#{'c' * 64}")

    expect(admit.build_id).not_to eq(old.id)
    expect(old.reload.receipt["attempt_consumed"]).to be(true)
    expect(ExecutionReservation.count).to eq(2)
  end

  # @spec CONTAINER-RUNTIME-083
  it "does not renew a consumed attempt with unchanged requirements" do
    build = ReviewDependencyBuild.find(admit.build_id)
    build.update!(status: "failed", receipt: build.receipt.merge("attempt_consumed" => true))

    expect(admit).to be_unavailable
    expect(ExecutionReservation.count).to eq(1)
  end

  # @spec CONTAINER-RUNTIME-083
  it "keeps successful unregistered builds waiting for registration" do
    build = ReviewDependencyBuild.find(admit.build_id)
    build.update!(status: "succeeded")

    expect(admit.reason).to eq("registration_required")
    expect(admit).to be_waiting
  end

  # @spec CONTAINER-RUNTIME-083
  it "requires immutable local content before reporting a registered image ready" do
    _build, image = register_build
    expect(admit).to be_ready
    allow(backend).to receive(:get_image).with(image.digest_reference).and_return(
      instance_double(Docker::Image, id: "sha256:#{'e' * 64}", info: { "Architecture" => "arm64" }))

    expect(admit).to be_unavailable
  end

  # @spec CONTAINER-RUNTIME-083
  it "does not misreport a revoked image as awaiting registration" do
    _build, image = register_build
    image.block!(reason: "revoked")

    expect(admit).to be_unavailable
  end

  # @spec CONTAINER-RUNTIME-083
  it "does not request preparation while central admission is disabled" do
    FeatureFlags.disable!(:central_execution_admission, project: project)

    expect(admit.reason).to eq("central_admission_disabled")
    expect(ReviewDependencyBuild.count).to eq(0)
  end
end
