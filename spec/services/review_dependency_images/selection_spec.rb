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

  it "uses an explicit prepared selection instead of a cached base image" do # @spec CONTAINER-RUNTIME-067 IMMUTABLE-IMAGE-002
    pr = create(:issue, :pull_request, project: project)
    run = create(:agent_run, project: project, issue: pr, goal: "review", source_pull_request_number: pr.github_number,
      external_metadata: { described_class::KEY => described_class.for_review(project: project, image_id: image.id) })
    run.record_runtime_image_selection!("resolved_image" => Containers::ImageResolver::BASE_IMAGE, "immutable" => false)
    allow(Docker::Image).to receive(:get).with(image.digest_reference).and_return(
      instance_double(Docker::Image, id: dependency_build.receipt["local_image_id"], info: { "Architecture" => "arm64" }))

    options = described_class.provision_options(run, {})

    expect(Containers::Provision.new(agent_run: run, **options).options[:image]).to eq(image.digest_reference)
  end

  context "with a native closeout verification run" do
    include PreparedCloseoutSpecHelpers

    let(:issue) { create(:issue, project: project) }
    let(:run) do
      create(:agent_run, project:, issue:, goal: "analyze_issue")
    end

    before do
      FeatureFlags.enable!(:prepared_closeout_dependencies, project: project)
      pin_prepared_closeout_fixture!(run:, image:)
    end

    it "snapshots an explicit closeout selection with its mode" do # @spec NATIVE-CLOSEOUT-VALIDATION-001
      expect(described_class.for_closeout(project: project, image_id: image.id))
        .to include("selection_mode" => "closeout", "image" => image.digest_reference, "build_id" => dependency_build.id)
    end

    it "requires the closeout selection flag" do # @spec NATIVE-CLOSEOUT-VALIDATION-001 CONTAINER-RUNTIME-090
      FeatureFlags.disable!(:prepared_closeout_dependencies, project: project)
      expect { described_class.for_closeout(project: project, image_id: image.id) }.to raise_error(ArgumentError, /disabled/)
    end

    it "re-resolves the pinned closeout selection for execution" do # @spec NATIVE-CLOSEOUT-VALIDATION-002
      allow(Docker::Image).to receive(:get).with(image.digest_reference).and_return(
        instance_double(Docker::Image, id: dependency_build.receipt["local_image_id"], info: { "Architecture" => "arm64" }))

      expect(described_class.current!(run)).to eq(run.external_metadata[described_class::KEY])
    end

    it "rejects a retired image before execution" do # @spec NATIVE-CLOSEOUT-VALIDATION-002
      run
      image.block!(reason: "Retired after pinning")

      expect { described_class.current!(run) }.to raise_error(described_class::UnavailableError, /revoked/)
    end

    it "rejects selection drift on a queued closeout run before provisioning" do # @spec NATIVE-CLOSEOUT-VALIDATION-002
      allow(Docker::Image).to receive(:get).with(image.digest_reference).and_return(
        instance_double(Docker::Image, id: dependency_build.receipt["local_image_id"], info: { "Architecture" => "arm64" }))
      run.update!(external_metadata: run.external_metadata.merge(described_class::KEY =>
        run.external_metadata[described_class::KEY].merge("build_id" => 999_999)))

      expect { described_class.provision_options(run, {}) }.to raise_error(described_class::UnavailableError, /selection changed/)
      expect(run.reload.external_metadata).to have_key(described_class::KEY)
    end

    it "rejects a wrong host before provisioning without falling back" do # @spec NATIVE-CLOSEOUT-VALIDATION-002
      expect { described_class.provision_options(run, container_host: "remote") }
        .to raise_error(described_class::UnavailableError, /selected host/)
      expect(run.reload.external_metadata).to have_key(described_class::KEY)
    end

    it "rejects a closeout selection on a non-closeout run" do
      run.update!(goal: "analyze_issue", synthetic: false)

      expect { described_class.current!(run) }.to raise_error(described_class::UnavailableError, /PR review/)
    end
  end

  context "when an automatic fast-path selection becomes unavailable" do
    let(:snapshot) { described_class.for_automatic_review(project: project, image_id: image.id) }
    let(:run) do
      create(:agent_run, project: project, goal: "review", trigger_type: "automatic",
        source_pull_request_number: 42, external_metadata: {
          described_class::KEY => snapshot,
          ReviewDependencyImages::AutomaticSelection::KEY => {
            "version" => 1, "status" => "selected", "head_sha" => "c" * 40, "agent_image_id" => image.id
          }
        })
    end

    before do
      FeatureFlags.enable!(:automatic_prepared_review_dependencies, project: project)
    end

    it "discards a rejected prepared runtime cached before container creation" do # @spec CONTAINER-RUNTIME-081 IMMUTABLE-IMAGE-002
      run.record_runtime_image_selection!("resolved_image" => image.digest_reference, "immutable" => false)
      image.block!(reason: "Revoked after image resolution")

      options = described_class.provision_options(run, {})

      expect(Containers::Provision.new(agent_run: run, **options).options[:image]).to eq(Containers::ImageResolver::BASE_IMAGE)
      expect(run.reload.external_metadata[ReviewDependencyImages::AutomaticSelection::KEY]).to include("status" => "fallback")
    end

    # @spec CONTAINER-RUNTIME-081
    %i[revoked missing changed_content wrong_host].each do |failure|
      it "uses ordinary container options without creating another run after #{failure}" do
        run
        options = { container_host: failure == :wrong_host ? "remote" : "local" }
        image.block!(reason: "Revoked after selection") if failure == :revoked
        allow(Docker::Image).to receive(:get).with(image.digest_reference).and_raise(Docker::Error::NotFoundError) if failure == :missing
        if failure == :changed_content
          allow(Docker::Image).to receive(:get).with(image.digest_reference).and_return(
            instance_double(Docker::Image, id: "sha256:#{'e' * 64}", info: { "Architecture" => "arm64" }))
        end

        expect { expect(described_class.provision_options(run, options)).to eq(options) }.not_to change(AgentRun, :count)
        expect(run.reload.external_metadata).not_to have_key(described_class::KEY)
        expect(run.external_metadata.fetch(ReviewDependencyImages::AutomaticSelection::KEY)).to include(
          "version" => 1, "status" => "fallback", "reason" => "image_validation_failed", "head_sha" => "c" * 40
        )
        expect(FeatureFlags.enabled?(:automatic_prepared_review_dependencies, project: project)).to be(true)
        expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
      end
    end

    # @spec CONTAINER-RUNTIME-080 CONTAINER-RUNTIME-081
    it "does not discard the selection of an existing live environment" do
      run.update!(container_id: "existing-live-container")
      image.block!(reason: "Revoked after provisioning")

      expect { described_class.provision_options(run, {}) }.to raise_error(described_class::UnavailableError)
      expect(run.reload.external_metadata.fetch(described_class::KEY)).to eq(snapshot)
    end

    # @spec CONTAINER-RUNTIME-080 CONTAINER-RUNTIME-081
    it "preserves an explicit selection that arrives while the image lookup fails" do
      run
      explicit = described_class.for_review(project: project, image_id: image.id)
      allow(Docker::Image).to receive(:get).with(image.digest_reference) do
        run.update!(external_metadata: run.external_metadata.merge(described_class::KEY => explicit))
        raise Docker::Error::NotFoundError
      end

      expect { described_class.provision_options(run, {}) }.to raise_error(described_class::UnavailableError)
      expect(run.reload.external_metadata.fetch(described_class::KEY)).to eq(explicit)
    end

    it "rejects a changed selection after successful image lookup without clearing its runtime" do # @spec CONTAINER-RUNTIME-067 CONTAINER-RUNTIME-080
      run.record_runtime_image_selection!("resolved_image" => "ordinary:cached")
      explicit = described_class.for_review(project: project, image_id: image.id)
      allow(Docker::Image).to receive(:get).with(image.digest_reference) do
        run.update!(external_metadata: run.external_metadata.merge(described_class::KEY => explicit))
        instance_double(Docker::Image, id: dependency_build.receipt["local_image_id"], info: { "Architecture" => "arm64" })
      end

      expect { described_class.provision_options(run, {}) }.to raise_error(described_class::UnavailableError)
      expect(run.reload.external_metadata.fetch(described_class::KEY)).to eq(explicit)
      expect(run.runtime_image_selection).to include("resolved_image" => "ordinary:cached")
    end

    # @spec CONTAINER-RUNTIME-080
    it "retains the rejection of an explicit conflicting image override" do
      run

      expect { described_class.provision_options(run, image: "explicit:override") }
        .to raise_error(described_class::UnavailableError, /override/)
      expect(run.reload.external_metadata.fetch(described_class::KEY)).to eq(snapshot)
    end

    # @spec CONTAINER-RUNTIME-081
    it "records a bounded transport lookup failure without exposing its private error text" do
      run
      allow(Docker::Image).to receive(:get).with(image.digest_reference)
        .and_raise(Docker::Error::DockerError, "private Docker transport detail")

      expect(described_class.provision_options(run, {})).to eq({})
      receipt = run.reload.external_metadata.fetch(ReviewDependencyImages::AutomaticSelection::KEY)
      expect(receipt).to include("status" => "fallback", "reason" => "image_validation_failed")
      expect(receipt.to_json).not_to include("private Docker transport detail")
    end
  end
end
