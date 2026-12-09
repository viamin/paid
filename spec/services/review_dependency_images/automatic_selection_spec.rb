# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::AutomaticSelection do
  let(:project) { create(:project, owner: "viamin", repo: "paid") }
  let(:issue) { create(:issue, :pull_request, project: project, github_number: 42) }
  let(:run) { create(:agent_run, :running, project: project, issue: issue, goal: "review", trigger_type: "automatic", source_pull_request_number: 42) }
  let(:client) { instance_double(GithubClient) }
  let(:base) { instance_double(Docker::Image, id: "sha256:#{'b' * 64}", info: { "Architecture" => "arm64" }) }
  let(:backend) { Containers::Backends::LocalDocker.new }
  let(:inputs) { { "Gemfile" => Digest::SHA256.hexdigest("gemfile"), "Gemfile.lock" => Digest::SHA256.hexdigest("lockfile") } }
  let(:manifest) do
    { "version" => 1, "project_id" => project.id, "repository" => project.full_name,
      "inputs" => inputs, "base_image" => base.id, "ruby_version" => RUBY_VERSION,
      "ruby_abi" => RbConfig::CONFIG.fetch("ruby_version"), "platform" => "aarch64-linux",
      "architecture" => "arm64", "recipe" => ReviewDependencyImages::Build.recipe_digest }
  end
  let!(:dependency_build) do
    create(:review_dependency_build, project: project, manifest: manifest,
      dependency_key: ReviewDependencyImages::Manifest.new(manifest).key, status: "succeeded",
      receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'d' * 64}" })
  end
  let!(:image) do
    create(:agent_image, account: project.account, architecture: "arm64", provenance: { "review_dependencies" => manifest }).tap do |record|
      dependency_build.update!(agent_image: record)
    end
  end

  before do
    FeatureFlags.enable!(:automatic_prepared_review_dependencies, project: project)
    allow(backend).to receive(:get_image).with(Containers::ImageResolver::BASE_IMAGE).and_return(base)
    allow(backend).to receive(:get_image).with(image.digest_reference).and_return(
      instance_double(Docker::Image, id: dependency_build.receipt.fetch("local_image_id"), info: { "Architecture" => "arm64" }))
    allow(client).to receive(:pull_request_ref_oids).with(project.full_name, 42).and_return(base: "b" * 40, head: "c" * 40)
    allow(client).to receive(:file_content).with(project.full_name, path: "Gemfile", ref: "c" * 40).and_return("gemfile")
    allow(client).to receive(:file_content).with(project.full_name, path: "Gemfile.lock", ref: "c" * 40).and_return("lockfile")
    allow(client).to receive(:file_content).with(project.full_name, path: "bin/install-temporal-build-tools", ref: "c" * 40).and_raise(GithubClient::NotFoundError)
    allow(client).to receive(:contents).with(project.full_name, path: "vendor", ref: "c" * 40).and_return([])
  end

  def admit
    described_class.call(run: run, backend: backend, input_client: client)
  end

  def admission
    run.reload.external_metadata["automatic_review_dependencies"]
  end

  it "uses the compatible image instead of a runtime cached before automatic selection" do # @spec CONTAINER-RUNTIME-080 IMMUTABLE-IMAGE-002
    run.record_runtime_image_selection!("resolved_image" => Containers::ImageResolver::BASE_IMAGE, "immutable" => false)

    admit

    allow(Docker::Image).to receive(:get).with(image.digest_reference).and_return(
      instance_double(Docker::Image, id: dependency_build.receipt["local_image_id"], info: { "Architecture" => "arm64" }))
    options = ReviewDependencyImages::Selection.provision_options(run, {})
    provisioner = Containers::Provision.new(agent_run: run, **options)
    expect(provisioner.options[:image]).to eq(image.digest_reference)
  end

  # @spec CONTAINER-RUNTIME-081
  it "keeps an admitted ordinary fallback instead of selecting the same image on provisioning retry" do
    run.update!(external_metadata: { described_class::KEY => {
      "version" => 1, "status" => "fallback", "reason" => "image_validation_failed", "head_sha" => "c" * 40
    } })
    expect(client).not_to receive(:pull_request_ref_oids)

    admit

    expect(run.reload.external_metadata).not_to have_key(ReviewDependencyImages::Selection::KEY)
    expect(admission).to include("status" => "fallback", "reason" => "image_validation_failed")
  end

  # @spec CONTAINER-RUNTIME-081
  it "does not replace a fallback admitted during input resolution", :readiness_selection_race do
    allow(client).to receive(:pull_request_ref_oids) do
      described_class.record_fallback!(run, reason: "image_validation_failed")
      { base: "b" * 40, head: "c" * 40 }
    end

    admit

    expect(run.reload.external_metadata).not_to have_key(ReviewDependencyImages::Selection::KEY)
    expect(admission).to include("status" => "fallback", "reason" => "image_validation_failed")
  end

  # @spec CONTAINER-RUNTIME-080 CONTAINER-RUNTIME-081
  it "falls back to ordinary container options when no compatible image exists" do
    dependency_build.update!(agent_image: nil)

    expect { admit }.not_to raise_error
    expect(admission).to include("status" => "fallback", "reason" => "compatible_image_unavailable")
    expect(ReviewDependencyImages::Selection.provision_options(run, {})).to eq({})
    expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
  end

  # @spec CONTAINER-RUNTIME-080 CONTAINER-RUNTIME-081
  it "records ordinary review execution without reading inputs or enabling the disabled fast path" do
    FeatureFlags.disable!(:automatic_prepared_review_dependencies, project: project)
    expect(client).not_to receive(:pull_request_ref_oids)

    admit

    expect(admission).to include("status" => "fallback", "reason" => "automatic_selection_disabled")
    expect(FeatureFlags.enabled?(:automatic_prepared_review_dependencies, project: project)).to be(false)
    expect(ReviewDependencyImages::Selection.provision_options(run, {})).to eq({})
  end

  # @spec CONTAINER-RUNTIME-080 CONTAINER-RUNTIME-081
  it "discards an unused automatic image selection when its fast path is disabled", :optional_image_revocation do
    admit
    FeatureFlags.disable!(:automatic_prepared_review_dependencies, project: project)

    admit

    expect(run.reload.external_metadata).not_to have_key(ReviewDependencyImages::Selection::KEY)
    expect(admission).to include("status" => "fallback", "reason" => "automatic_selection_disabled")
    expect(ReviewDependencyImages::Selection.provision_options(run, {})).to eq({})
    expect(client).to have_received(:pull_request_ref_oids).once
  end

  describe ".recovery_available?" do
    def recoverable
      described_class.recovery_available?(project: project, pr_number: 42,
        head_sha: "c" * 40, backend: backend, input_client: client)
    end

    before do
      prepared = instance_double(Docker::Image, id: dependency_build.receipt.fetch("local_image_id"),
        info: { "Architecture" => "arm64" })
      allow(backend).to receive(:get_image).with(image.digest_reference).and_return(prepared)
    end

    # @spec CONTAINER-RUNTIME-081
    it "admits recovery only for a verified unattempted current-head image without creating a run" do
      expect { expect(recoverable).to be(true) }.not_to change(AgentRun, :count)
      expect(run.reload.external_metadata).not_to have_key(described_class::KEY)
    end

    # @spec CONTAINER-RUNTIME-081
    it "does not repeat a selected image at the same head, even after a failed attempt" do
      admit
      run.update!(status: "failed")
      expect(recoverable).to be(false)
    end

    # @spec CONTAINER-RUNTIME-081
    %w[failed timeout no_output].each do |status|
      it "retains normal #{status} retries after the prepared environment was verified" do
        admit
        run.update!(status: status, base_commit_sha: "b" * 40, expected_remote_head_sha: "c" * 40, external_metadata: run.external_metadata.merge(
          "review_dependency_capability" => { "status" => "available" }
        ))
        expect(recoverable).to be(true)
      end
    end

    # @spec CONTAINER-RUNTIME-081
    it "retains the environment stop after a verified run already posted its review" do
      admit
      run.update!(status: "failed", base_commit_sha: "b" * 40, expected_remote_head_sha: "c" * 40, review_posted_at: Time.current, external_metadata: run.external_metadata.merge(
        "review_dependency_capability" => { "status" => "available" }
      ))
      expect(recoverable).to be(false)
    end

    # @spec CONTAINER-RUNTIME-081
    it "retains a later unavailable outcome even when earlier verification succeeded" do
      admit
      run.update!(status: "failed", base_commit_sha: "b" * 40, expected_remote_head_sha: "c" * 40, external_metadata: run.external_metadata.merge(
        described_class::KEY => admission.merge("status" => "unavailable"),
        "review_dependency_capability" => { "status" => "available" }
      ))
      expect(recoverable).to be(false)
    end

    # @spec CONTAINER-RUNTIME-081
    it "does not use an older verified failure to override a newer review attempt" do
      admit
      run.update!(status: "failed", base_commit_sha: "b" * 40, expected_remote_head_sha: "c" * 40, external_metadata: run.external_metadata.merge(
        "review_dependency_capability" => { "status" => "available" }
      ))
      create(:agent_run, :failed, project: project, goal: "review", trigger_type: "automatic", source_pull_request_number: 42)
      expect(recoverable).to be(false)
    end

    # @spec CONTAINER-RUNTIME-081
    it "does not repeat an explicit review image already attempted at the checked-out head" do
      run.update!(base_commit_sha: "b" * 40, expected_remote_head_sha: "c" * 40, external_metadata: {
        ReviewDependencyImages::Selection::KEY => { "agent_image_id" => image.id }
      })
      expect(recoverable).to be(false)
    end

    # @spec CONTAINER-RUNTIME-081
    it "allows a different compatible image after an earlier environment failed" do
      run.update!(external_metadata: { described_class::KEY => {
        "version" => 1, "head_sha" => "c" * 40, "agent_image_id" => image.id + 1,
        "status" => "unavailable"
      } })
      expect(recoverable).to be(true)
    end

    # @spec CONTAINER-RUNTIME-081
    it "does not read inputs while automatic selection is disabled" do
      FeatureFlags.disable!(:automatic_prepared_review_dependencies, project: project)
      expect(client).not_to receive(:pull_request_ref_oids)
      expect(recoverable).to be(false)
    end

    # @spec CONTAINER-RUNTIME-081
    [ :moved_head, :missing_image, :revoked, :wrong_base, :changed_content, :input_failure ].each do |failure|
      it "retains the environment stop for #{failure}" do
        allow(client).to receive(:pull_request_ref_oids).and_return(head: "e" * 40) if failure == :moved_head
        dependency_build.update!(agent_image: nil) if failure == :missing_image
        image.block!(reason: "revoked") if failure == :revoked
        allow(base).to receive(:id).and_return("sha256:#{'e' * 64}") if failure == :wrong_base
        allow(backend).to receive(:get_image).with(image.digest_reference).and_return(
          instance_double(Docker::Image, id: "sha256:#{'f' * 64}", info: { "Architecture" => "arm64" })
        ) if failure == :changed_content
        allow(client).to receive(:contents).and_raise(GithubClient::ApiError.new("private", status: 503)) if failure == :input_failure
        expect(recoverable).to be(false)
      end
    end
  end

  # @spec CONTAINER-RUNTIME-080
  it "selects compatible registered dependencies across source-only head changes without changing pilot flags" do
    expect { admit }.not_to change(ReviewDependencyBuild, :count)
    expect(run.reload.external_metadata[ReviewDependencyImages::Selection::KEY]).to include("agent_image_id" => image.id, "selection_mode" => "automatic")
    expect(admission).to include("status" => "selected", "head_sha" => "c" * 40)
    expect(FeatureFlags.enabled?(:prepared_review_dependencies, project: project)).to be(false)
    expect(FeatureFlags.enabled?(:prepared_review_dependency_builds, project: project)).to be(false)
    expect(ReviewDependencyImages::Selection.current!(run)).to be_present
  end

  [ :manual, :non_review, :live_environment ].each do |mode|
    # @spec CONTAINER-RUNTIME-080
    it "preserves the existing #{mode} path without input reads" do
      run.update!(trigger_type: "manual") if mode == :manual
      run.update!(goal: "create_pr") if mode == :non_review
      run.update!(container_id: "already-live") if mode == :live_environment
      expect(client).not_to receive(:pull_request_ref_oids)
      admit
      expect(admission).to be_nil
    end
  end

  # @spec CONTAINER-RUNTIME-080
  it "preserves an explicit pilot selection" do
    FeatureFlags.enable!(:prepared_review_dependencies, project: project)
    snapshot = ReviewDependencyImages::Selection.for_review(project: project, image_id: image.id)
    run.update!(external_metadata: { ReviewDependencyImages::Selection::KEY => snapshot })
    expect(client).not_to receive(:pull_request_ref_oids)
    admit
    expect(run.reload.external_metadata[ReviewDependencyImages::Selection::KEY]).to eq(snapshot)
  end

  # @spec CONTAINER-RUNTIME-080
  it "does not reselect or read another head on an activity retry" do
    admit
    snapshot = run.reload.external_metadata.deep_dup
    expect(client).not_to receive(:pull_request_ref_oids)
    admit
    expect(run.reload.external_metadata).to eq(snapshot)
  end

  [ :changed_inputs, :wrong_base, :wrong_runtime, :wrong_host, :revoked, :unclean ].each do |mismatch|
    # @spec CONTAINER-RUNTIME-080 CONTAINER-RUNTIME-081
    it "uses ordinary review execution for #{mismatch}" do
      allow(client).to receive(:file_content).with(project.full_name, path: "Gemfile.lock", ref: "c" * 40).and_return("changed") if mismatch == :changed_inputs
      allow(base).to receive(:id).and_return("sha256:#{'e' * 64}") if mismatch == :wrong_base
      dependency_build.update!(manifest: manifest.merge("ruby_version" => "0.0.0")) if mismatch == :wrong_runtime
      dependency_build.update!(container_host: "remote") if mismatch == :wrong_host
      image.block!(reason: "revoked") if mismatch == :revoked
      dependency_build.update!(receipt: dependency_build.receipt.merge("cleanup_verified" => false)) if mismatch == :unclean

      expect { admit }.not_to raise_error
      expect(admission).to include("status" => "fallback", "head_sha" => "c" * 40)
      expect(run.external_metadata[ReviewDependencyImages::Selection::KEY]).to be_nil
    end
  end

  # @spec CONTAINER-RUNTIME-081
  it "bounds failed input reads and preserves a typed reason without provider output" do
    allow(client).to receive(:contents).and_raise(GithubClient::ApiError.new("private transport detail", status: 503))
    expect { admit }.not_to raise_error
    expect(admission).to include("status" => "fallback", "reason" => "dependency_inputs_unavailable")
    expect(admission.to_json).not_to include("private transport detail")
  end

  # @spec CONTAINER-RUNTIME-081
  it "binds fallback attempt history to the current checked-out head" do
    FeatureFlags.disable!(:automatic_prepared_review_dependencies, project: project)
    admit
    run.update!(base_commit_sha: "b" * 40, expected_remote_head_sha: "c" * 40)

    expect(described_class.fallback_attempted?(project: project, pr_number: 42, head_sha: "c" * 40)).to be(true)
    expect(described_class.fallback_attempted?(project: project, pr_number: 42, head_sha: "e" * 40)).to be(false)
  end

  # @spec CONTAINER-RUNTIME-081
  it "records later image validation failure without replacing the admitted head" do
    admit
    described_class.record_unavailable!(run, reason: "image_validation_failed")
    expect(admission).to include("status" => "unavailable", "head_sha" => "c" * 40, "reason" => "image_validation_failed")
  end

  # @spec CONTAINER-RUNTIME-080 CONTAINER-RUNTIME-081
  it "preserves ordinary image options when no compatible prepared image exists" do
    dependency_build.update!(agent_image: nil)
    admit
    options = { container_host: "local", image: "ordinary-review:latest" }

    expect(ReviewDependencyImages::Selection.provision_options(run, options)).to eq(options)
    expect(admission).to include("status" => "fallback", "head_sha" => "c" * 40)
  end

  # @spec CONTAINER-RUNTIME-081
  it "falls back without inventing a head when the ref read cannot finish" do
    allow(client).to receive(:pull_request_ref_oids).and_raise(GithubClient::ApiError.new("unavailable", status: 503))
    expect { admit }.not_to raise_error
    expect(admission).to include("status" => "fallback")
    expect(admission["head_sha"]).to be_nil
  end

  # @spec CONTAINER-RUNTIME-080
  it "rechecks automatic selection authorization before provisioning a saved snapshot" do
    admit
    FeatureFlags.disable!(:automatic_prepared_review_dependencies, project: project)
    expect { ReviewDependencyImages::Selection.current!(run) }
      .to raise_error(ReviewDependencyImages::Selection::UnavailableError, /disabled/)
  end

  # @spec CONTAINER-RUNTIME-080
  it "reuses project-scoped immutable hashes across reviews of the same source" do
    allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new)
    admit
    other_run = create(:agent_run, :running, project: project, goal: "review", trigger_type: "automatic", source_pull_request_number: 43)
    allow(client).to receive(:pull_request_ref_oids).with(project.full_name, 43).and_return(head: "c" * 40)
    described_class.call(run: other_run, backend: backend, input_client: client)

    expect(client).to have_received(:contents).with(project.full_name, path: "vendor", ref: "c" * 40).once
    expect(other_run.reload.external_metadata[ReviewDependencyImages::Selection::KEY]["agent_image_id"]).to eq(image.id)
  end

  # @spec CONTAINER-RUNTIME-081
  it "does not turn ordinary fallback execution into an unexecuted image failure" do
    dependency_build.update!(agent_image: nil)
    expect { admit }.not_to raise_error
    described_class.record_unavailable!(run, reason: "image_validation_failed")
    expect(admission).to include("status" => "fallback", "reason" => "compatible_image_unavailable")
  end

  # @spec CONTAINER-RUNTIME-081
  it "stops input resolution at the declared deadline" do
    allow(Timeout).to receive(:timeout).and_call_original
    allow(Timeout).to receive(:timeout).with(60, described_class::InputDeadlineExceeded).and_raise(described_class::InputDeadlineExceeded)
    expect(client).not_to receive(:pull_request_ref_oids)
    expect { admit }.not_to raise_error
    expect(admission["status"]).to eq("fallback")
  end

  # @spec CONTAINER-RUNTIME-081
  it "propagates cancellation without relabeling it as environment failure" do
    allow(client).to receive(:pull_request_ref_oids).and_raise(Temporalio::Error::CanceledError.new("cancelled"))
    expect { admit }.to raise_error(Temporalio::Error::CanceledError)
    expect(admission).to be_nil
  end

  # @spec CONTAINER-RUNTIME-080
  it "does not borrow a build from another project with the same manifest key" do
    dependency_build.update!(status: "failed")
    other = create(:project, account: project.account)
    create(:review_dependency_build, project: other, status: "succeeded", dependency_key: dependency_build.dependency_key, manifest: manifest)
    expect { admit }.not_to raise_error
    expect(run.reload.external_metadata[ReviewDependencyImages::Selection::KEY]).to be_nil
  end

  # @spec CONTAINER-RUNTIME-080
  it "does not replace an explicit selection that arrives during input resolution" do
    FeatureFlags.enable!(:prepared_review_dependencies, project: project)
    explicit = ReviewDependencyImages::Selection.for_review(project: project, image_id: image.id)
    allow(client).to receive(:pull_request_ref_oids) do
      run.with_lock { run.update!(external_metadata: { ReviewDependencyImages::Selection::KEY => explicit }) }
      raise GithubClient::ApiError.new("unavailable", status: 503)
    end
    admit
    expect(run.reload.external_metadata[ReviewDependencyImages::Selection::KEY]).to eq(explicit)
    expect(admission).to be_nil
  end

  # @spec CONTAINER-RUNTIME-080
  it "retains the development-only boundary before source reads" do
    allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("production"))
    expect(client).not_to receive(:pull_request_ref_oids)
    expect { admit }.not_to raise_error
    expect(admission["reason"]).to eq("unsupported_environment")
  end

  # @spec CONTAINER-RUNTIME-081
  it "records a raw GitHub transport timeout as a typed environment failure" do
    allow(client).to receive(:pull_request_ref_oids).and_raise(Faraday::TimeoutError.new("private transport detail"))
    expect { admit }.not_to raise_error
    expect(admission["status"]).to eq("fallback")
    expect(admission.to_json).not_to include("private transport detail")
  end

  describe "fallback head provenance" do
    subject(:attempted) { described_class.fallback_attempted?(project:, pr_number: 42, head_sha: "c" * 40) }

    before do
      FeatureFlags.disable!(:automatic_prepared_review_dependencies, project:)
      admit
    end

    it "uses the checked-out head when the base is a distinct merge-base" do # @spec CONTAINER-RUNTIME-081
      run.update!(base_commit_sha: "b" * 40, expected_remote_head_sha: "c" * 40)

      expect(attempted).to be(true)
    end

    it "does not treat the merge-base as the reviewed head" do # @spec CONTAINER-RUNTIME-081
      run.update!(base_commit_sha: "c" * 40, expected_remote_head_sha: "e" * 40)

      expect(attempted).to be(false)
    end

    it "retains legacy checked-out head provenance" do # @spec CONTAINER-RUNTIME-081
      run.update!(base_commit_sha: "b" * 40, expected_remote_head_sha: nil,
        external_metadata: run.external_metadata.merge("pre_run_head_sha" => "c" * 40))

      expect(attempted).to be(true)
    end

    it "uses the admitted head before checkout records a head" do # @spec CONTAINER-RUNTIME-081
      run.update!(base_commit_sha: "b" * 40, expected_remote_head_sha: nil,
        external_metadata: run.external_metadata.merge(described_class::KEY => admission.merge("head_sha" => "c" * 40)))

      expect(attempted).to be(true)
    end

    it "prefers checkout provenance when admission refers to an older head" do # @spec CONTAINER-RUNTIME-081
      run.update!(base_commit_sha: "b" * 40, expected_remote_head_sha: "e" * 40,
        external_metadata: run.external_metadata.merge(described_class::KEY => admission.merge("head_sha" => "c" * 40)))

      expect(attempted).to be(false)
    end
  end

  context "when checkout advances past the admitted source without changing dependencies" do
    before do
      admit
      run.update!(status: "failed", base_commit_sha: "b" * 40, expected_remote_head_sha: "e" * 40,
        external_metadata: run.external_metadata.merge("review_dependency_capability" => { "status" => "available" }))
      allow(client).to receive(:pull_request_ref_oids).with(project.full_name, 42)
        .and_return(base: "b" * 40, head: "e" * 40)
      allow(client).to receive(:file_content).with(project.full_name, path: "Gemfile", ref: "e" * 40).and_return("gemfile")
      allow(client).to receive(:file_content).with(project.full_name, path: "Gemfile.lock", ref: "e" * 40).and_return("lockfile")
      allow(client).to receive(:file_content).with(project.full_name, path: "bin/install-temporal-build-tools", ref: "e" * 40)
        .and_raise(GithubClient::NotFoundError)
      allow(client).to receive(:contents).with(project.full_name, path: "vendor", ref: "e" * 40).and_return([])
    end

    it "retains bounded retries of the verified image at the actual checkout head" do # @spec CONTAINER-RUNTIME-081
      expect(described_class.recovery_available?(project:, pr_number: 42,
        head_sha: "e" * 40, backend:, input_client: client)).to be(true)
    end

    context "without a verified capability" do
      before do
        run.update!(external_metadata: run.external_metadata.merge("review_dependency_capability" => { "status" => "unavailable" }))
      end

      it "retains the stop for the already-attempted image at that checkout" do # @spec CONTAINER-RUNTIME-081
        expect(described_class.recovery_available?(project:, pr_number: 42,
          head_sha: "e" * 40, backend:, input_client: client)).to be(false)
      end
    end
  end
end
