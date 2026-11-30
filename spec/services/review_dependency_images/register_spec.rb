# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::Register do # @spec CONTAINER-RUNTIME-066
  let(:record) { create(:review_dependency_build, status: "succeeded", completed_at: Time.current, receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" }) }
  let(:backend) { Containers::Backends::LocalDocker.new }
  let(:reference) { "ghcr.io/viamin/paid-review-dependencies@sha256:#{'b' * 64}" }

  before do
    FeatureFlags.enable!(:prepared_review_dependency_builds, project: record.project)
    allow(backend).to receive(:get_image).with(reference).and_return(instance_double(Docker::Image, id: record.receipt["local_image_id"], info: { "RepoDigests" => [ reference ], "Architecture" => "arm64" }))
  end

  it "registers the exact published artifact once with retained provenance" do
    image = described_class.call(build: record, user: record.user, reference: reference, backend: backend)
    expect(image.provenance).to include("review_dependencies" => record.manifest, "review_dependency_build_id" => record.id)
    expect(record.reload.agent_image).to eq(image)
    expect(FeatureFlags.enabled?(:prepared_review_dependencies, project: record.project)).to be(false)
    expect { described_class.call(build: record, user: record.user, reference: reference, backend: backend) }.not_to change(AgentImage, :count)
  end

  it "rejects a bare local image ID and failed cleanup" do
    expect { described_class.call(build: record, user: record.user, reference: record.receipt["local_image_id"], backend: backend) }.to raise_error(ArgumentError, /Published OCI/)
    record.update!(receipt: record.receipt.merge("cleanup_verified" => false))
    expect { described_class.call(build: record, user: record.user, reference: reference, backend: backend) }.to raise_error(ArgumentError, /cleaned-up/)
  end

  it "refuses a different image under the supplied digest" do
    allow(backend).to receive(:get_image).with(reference).and_return(instance_double(Docker::Image, id: "sha256:#{'f' * 64}"))
    expect { described_class.call(build: record, user: record.user, reference: reference, backend: backend) }.to raise_error(ArgumentError, /differs/)
    expect(record.reload.agent_image).to be_nil
  end

  # @spec CONTAINER-RUNTIME-072
  it "uses the actual recovered image creation time without changing the failed observation timestamp" do
    original_completed_at = record.reload.completed_at
    image_created_at = (original_completed_at + 20.seconds).change(nsec: 0)
    record.update!(receipt: record.receipt.merge("commit_recovery" => { "image_created_at" => image_created_at.utc.iso8601 }))
    allow(backend).to receive(:get_image).with(reference).and_return(instance_double(Docker::Image,
      id: record.receipt["local_image_id"], info: { "RepoDigests" => [ reference ], "Architecture" => "arm64" }))

    image = described_class.call(build: record, user: record.user, reference: reference, backend: backend)

    expect(image.built_at).to eq(image_created_at)
    expect(record.reload.completed_at).to eq(original_completed_at)
  end
end
