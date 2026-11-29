# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::Selection do # @spec CONTAINER-RUNTIME-067
  let(:project) { create(:project) }
  let(:image) { create(:agent_image, architecture: "arm64", account: project.account, provenance: { "review_dependencies" => dependency_build.manifest }) }
  let(:dependency_build) { create(:review_dependency_build, project: project, status: "succeeded", receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" }) }

  before do
    FeatureFlags.enable!(:prepared_review_dependencies, project: project)
    dependency_build.update!(agent_image: image)
  end

  it "snapshots the exact active image and source identity" do
    expect(FeatureFlags.enabled?(:prepared_review_dependency_builds, project: project)).to be(false)
    snapshot = described_class.for_review(project: project, image_id: image.id)
    expect(snapshot).to include("image" => image.digest_reference, "manifest" => dependency_build.manifest, "host" => "local")
  end

  it "does not authorize selection when only preparation is enabled" do # @spec CONTAINER-RUNTIME-071
    FeatureFlags.enable!(:prepared_review_dependency_builds, project: project)
    FeatureFlags.disable!(:prepared_review_dependencies, project: project)
    expect { described_class.for_review(project: project, image_id: image.id) }.to raise_error(ArgumentError, /disabled/)
  end

  it "refuses an image registered for another project in the same account" do
    other = create(:project, account: project.account)
    FeatureFlags.enable!(:prepared_review_dependencies, project: other)
    expect { described_class.for_review(project: other, image_id: image.id) }.to raise_error(ActiveRecord::RecordNotFound)
  end

  it "refuses revoked images and changed provenance after run confirmation" do
    snapshot = described_class.for_review(project: project, image_id: image.id)
    pr = create(:issue, :pull_request, project: project)
    run = create(:agent_run, project: project, issue: pr, goal: "review", source_pull_request_number: pr.github_number, external_metadata: { described_class::KEY => snapshot })
    image.block!(reason: "No longer approved")
    expect { described_class.current!(run) }.to raise_error(ArgumentError, /revoked/)
  end

  it "rejects a wrong admitted host before provisioning" do
    snapshot = described_class.for_review(project: project, image_id: image.id)
    pr = create(:issue, :pull_request, project: project)
    run = build(:agent_run, project: project, issue: pr, goal: "review", source_pull_request_number: pr.github_number, external_metadata: { described_class::KEY => snapshot })
    expect { described_class.provision_options(run, container_host: "remote") }.to raise_error(ArgumentError, /selected host/)
  end

  it "preserves normal run options without a prepared-image selection" do
    run = build(:agent_run, project: project)
    expect(described_class.provision_options(run, image: "existing:tag")).to eq(image: "existing:tag")
  end
end
