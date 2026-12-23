# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewDependencyImages::CloseoutSelection do
  let(:project) { create(:project, owner: "viamin", repo: "paid") }
  let(:issue) { create(:issue, project:, github_number: 41) }
  let(:recipe) { create(:pre_commit_requirement, project:, account: project.account, command: "bin/check", enabled: true) }
  let(:mapping) do |example|
    StagedCloseoutAdoption::Mappings.approve(project:, actor: dependency_build.user, issue:, attributes: {
      criterion_key: "Merged evidence", stage: "merged_revision", phase: "release_deployment",
      target_shape: "source_pr_merged_revision", execution_path: "technical_prerequisite",
      target_key: recipe.id, freshness_seconds: 60, retry_policy: { "max_attempts" => example.metadata.fetch(:max_attempts, 1) }
    })
  end
  let(:run) do
    create(:agent_run, :running, project:, issue:, agent_type: "internal_agent",
      goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, synthetic: true,
      source_pull_request_number: 42, base_commit_sha: "c" * 40,
      closeout_mapping_id: mapping.id, closeout_criterion_key: mapping.criterion_key,
      closeout_recipe_version: mapping.target_version, closeout_recipe_digest: mapping.target_digest)
  end
  let(:client) { instance_double(GithubClient) }
  let(:backend) { Containers::Backends::LocalDocker.new }
  let(:manifest) do
    { "version" => 1, "project_id" => project.id, "repository" => project.full_name,
      "inputs" => { "Gemfile" => Digest::SHA256.hexdigest("gemfile"), "Gemfile.lock" => Digest::SHA256.hexdigest("lockfile") },
      "base_image" => "sha256:#{'b' * 64}", "ruby_version" => RUBY_VERSION, "ruby_abi" => RbConfig::CONFIG.fetch("ruby_version"),
      "platform" => "aarch64-linux", "architecture" => "arm64", "recipe" => ReviewDependencyImages::Build.recipe_digest }
  end
  let!(:dependency_build) do
    create(:review_dependency_build, project:, manifest:, source_revision: "a" * 40,
      dependency_key: ReviewDependencyImages::Manifest.new(manifest).key, status: "succeeded",
      receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'d' * 64}" })
  end
  let!(:image) do
    create(:agent_image, account: project.account, architecture: "arm64", provenance: { "review_dependencies" => manifest }).tap do |record|
      dependency_build.update!(agent_image: record)
    end
  end

  before do
    FeatureFlags.enable!(:automation_phases, project:)
    FeatureFlags.enable!(:prepared_closeout_dependencies, project:)
    project.update!(automation_phase_settings: { "phases" => { "release_deployment" => true } })
    StagedCloseoutAdoption::Enroll.call(project:, actor: dependency_build.user, enabled: true)
    create(:issue, :pull_request, project:, parent_issue: issue, github_number: 42,
      github_state: "closed", pr_review_phase: "merged", merged_commit_sha: "c" * 40)
    create(:agent_run, :completed, project:, issue:, goal: "analyze_issue", reconciliation: { "assessment" => {
      "source_revision" => PartialCloseouts::Assessment.source_revision_for(issue),
      "intent_revision" => PartialCloseouts::Assessment.intent_revision_for(issue),
      "criteria" => [ { "criterion" => "Merged evidence", "state" => "unmet" } ], "gaps" => []
    } })
    allow(backend).to receive(:get_image).with(Containers::ImageResolver::BASE_IMAGE).and_return(
      instance_double(Docker::Image, id: manifest.fetch("base_image"), info: { "Architecture" => "arm64" }))
    allow(backend).to receive(:get_image).with(image.digest_reference).and_return(
      instance_double(Docker::Image, id: dependency_build.receipt.fetch("local_image_id"), info: { "Architecture" => "arm64" }))
    allow(client).to receive(:file_content).with(project.full_name, path: "Gemfile", ref: "c" * 40).and_return("gemfile")
    allow(client).to receive(:file_content).with(project.full_name, path: "Gemfile.lock", ref: "c" * 40).and_return("lockfile")
    allow(client).to receive(:file_content).with(project.full_name, path: "bin/install-temporal-build-tools", ref: "c" * 40)
      .and_raise(GithubClient::NotFoundError)
    allow(client).to receive(:contents).with(project.full_name, path: "vendor", ref: "c" * 40).and_return([])
  end

  def select_image
    described_class.call(run:, container_host: "local", backend:, input_client: client)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-001
  it "pins a matching registered image built at a different source revision" do
    original = run.attributes.slice("status", "base_commit_sha", "closeout_mapping_id", "closeout_recipe_digest", "closeout_verification_generation")

    expect { select_image }.not_to change(AgentRun, :count)

    selected = run.reload.external_metadata.fetch(ReviewDependencyImages::Selection::KEY)
    expect(selected).to include("selection_mode" => "closeout", "agent_image_id" => image.id, "source_revision" => "a" * 40)
    expect(run.external_metadata.fetch(described_class::KEY)).to include("status" => "selected", "target_revision" => "c" * 40)
    expect(run.attributes.slice(*original.keys)).to eq(original)
    expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-001
  it "does not inspect dependencies when the separate closeout feature is disabled" do
    FeatureFlags.disable!(:prepared_closeout_dependencies, project:)

    select_image

    expect(run.reload.external_metadata).not_to have_key(ReviewDependencyImages::Selection::KEY)
    expect(client).not_to have_received(:file_content)
    expect(backend).not_to have_received(:get_image)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "rejects changed locked inputs without building or falling back" do
    allow(client).to receive(:file_content).with(project.full_name, path: "Gemfile.lock", ref: "c" * 40).and_return("different lockfile")

    expect { select_image }.to raise_error(ReviewDependencyImages::Selection::UnavailableError)

    expect(run.reload.external_metadata).not_to have_key(ReviewDependencyImages::Selection::KEY)
    expect(run.external_metadata.fetch(described_class::KEY)).to include("status" => "unavailable")
    expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "rejects a selected image whose actual architecture changed" do
    allow(backend).to receive(:get_image).with(image.digest_reference).and_return(
      instance_double(Docker::Image, id: dependency_build.receipt.fetch("local_image_id"), info: { "Architecture" => "amd64" }))

    expect { select_image }.to raise_error(ReviewDependencyImages::Selection::UnavailableError)
    expect(run.reload.external_metadata).not_to have_key(ReviewDependencyImages::Selection::KEY)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "retains a pinned selection when its authority is disabled instead of substituting an image" do
    select_image
    pinned = run.reload.external_metadata.fetch(ReviewDependencyImages::Selection::KEY)
    FeatureFlags.disable!(:prepared_closeout_dependencies, project:)

    expect { select_image }.to raise_error(ReviewDependencyImages::Selection::UnavailableError)
    expect(run.reload.external_metadata.fetch(ReviewDependencyImages::Selection::KEY)).to eq(pinned)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "rejects queued target drift even when the replacement could share dependencies" do
    select_image
    run.update!(base_commit_sha: "e" * 40)

    expect { select_image }.to raise_error(ReviewDependencyImages::Selection::UnavailableError)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "rejects a revoked mapping before reusing a selected image" do
    select_image
    StagedCloseoutAdoption::Mappings.revoke(mapping:, project:, actor: dependency_build.user, issue:, attributes: {})

    expect { select_image }.to raise_error(ReviewDependencyImages::Selection::UnavailableError)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "rejects an issue-paused run before selecting dependencies" do
    issue.update_column(:paused, true)

    expect { select_image }.to raise_error(ReviewDependencyImages::Selection::UnavailableError, /authority is unavailable/)
    expect(client).not_to have_received(:file_content)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "rejects a changed reviewed recipe before image selection" do
    run
    recipe.update!(command: "bin/another-check")

    expect { select_image }.to raise_error(ReviewDependencyImages::Selection::UnavailableError)
    expect(run.reload.external_metadata).not_to have_key(ReviewDependencyImages::Selection::KEY)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "rejects an unsupported host before reading repository inputs" do
    expect {
      described_class.call(run:, container_host: "other", backend:, input_client: client)
    }.to raise_error(ReviewDependencyImages::Selection::UnavailableError)

    expect(client).not_to have_received(:file_content)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "refuses retirement of a pinned image" do
    select_image
    image.block!(reason: "Retired")

    expect { select_image }.to raise_error(ReviewDependencyImages::Selection::UnavailableError)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "rejects a selection copied from another run", max_attempts: 2 do
    select_image
    original_identity = described_class.identity_for!(run)
    run.update!(status: "failed", completed_at: 2.minutes.ago,
      verification_result: { "closeout_verification" => { "technical_evidence" => { "cleanup" => { "completed" => true } } } })
    source_pr = project.issues.find_by!(github_number: run.source_pull_request_number, is_pull_request: true)
    other = CloseoutVerifications::Admit.call(source_pr:, merge_commit_sha: run.base_commit_sha).runs.fetch(0)
    expect(other.closeout_verification_generation).to eq(1)
    other.update!(status: "running", external_metadata: run.reload.external_metadata.deep_dup)
    expect(described_class.identity_for!(other).except("run_id")).to eq(original_identity.except("run_id"))

    expect { ReviewDependencyImages::Selection.current!(other) }
      .to raise_error(ReviewDependencyImages::Selection::UnavailableError, /identity changed/)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "refuses drift that occurs while immutable inputs are being read" do
    allow(ReviewDependencyImages::Requirements).to receive(:call).and_wrap_original do |method, **arguments|
      result = method.call(**arguments)
      run.update!(base_commit_sha: "e" * 40)
      result
    end

    expect { select_image }.to raise_error(ReviewDependencyImages::Selection::UnavailableError)

    expect(run.reload.external_metadata).not_to have_key(ReviewDependencyImages::Selection::KEY)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "keeps input lookup expiry unavailable without scheduling preparation" do
    allow(ReviewDependencyImages::Requirements).to receive(:call).and_raise(described_class::InputDeadlineExceeded)

    expect { select_image }.to raise_error(ReviewDependencyImages::Selection::UnavailableError)

    expect(run.reload.external_metadata.fetch(described_class::KEY)).to include("status" => "unavailable")
    expect(BuildReviewDependencyImageJob).not_to have_been_enqueued
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002
  it "rechecks source intent changed during dependency lookup" do
    allow(ReviewDependencyImages::Requirements).to receive(:call).and_wrap_original do |method, **arguments|
      result = method.call(**arguments)
      issue.update!(body: "Changed acceptance scope")
      result
    end

    expect { select_image }.to raise_error(ReviewDependencyImages::Selection::UnavailableError)
    expect(run.reload.external_metadata).not_to have_key(ReviewDependencyImages::Selection::KEY)
  end

  # @spec NATIVE-CLOSEOUT-VALIDATION-002 NATIVE-CLOSEOUT-VALIDATION-004
  it "refuses a pinned environment after its execution budget is withdrawn" do
    select_image
    original = run.attributes.slice("closeout_verification_generation", "closeout_recipe_digest")
    allow(CostBudgets::Check).to receive(:call).with(project, agent_run: run).and_return(allowed: false, reason: "hard_stop")

    expect { select_image }.to raise_error(ReviewDependencyImages::Selection::UnavailableError, /budget/)
    expect(run.reload.attributes.slice(*original.keys)).to eq(original)
  end
end
