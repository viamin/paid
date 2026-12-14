# frozen_string_literal: true

require "rails_helper"

RSpec.describe TechnicalPrerequisites::StartLocalSnapshotValidation do
  let(:project) { create(:project) }
  let(:issue) { create(:issue, project:) }
  let(:actor) { create(:user, :owner, account: project.account) }
  let(:requirement) { create(:pre_commit_requirement, project:, account: project.account, run_before_commit: false) }
  let(:patch) { "diff --git a/lib/example.rb b/lib/example.rb\n--- a/lib/example.rb\n+++ b/lib/example.rb\n@@ -1 +1 @@\n-old\n+new\n" }

  def submit(**overrides)
    described_class.call(**{ project:, issue:, actor:, requirement:, parent_revision: "a" * 40,
      patch:, patch_sha256: Digest::SHA256.hexdigest(patch), criterion: "Private repair QA" }.merge(overrides))
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "durably queues a digest-bound local patch through the normal scheduler" do
    result = nil
    expect { result = submit }.to change(AgentRun, :count).by(1)

    expect(result).to be_success
    recipe = result.agent_run.external_metadata.fetch(TechnicalPrerequisites::RECIPE_KEY)
    expect(recipe).to include("source_kind" => "local_snapshot", "parent_revision" => "a" * 40,
      "patch_sha256" => Digest::SHA256.hexdigest(patch), "tested_files" => [ "lib/example.rb" ])
    expect(ProcessRunQueueJob).to have_been_enqueued
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects tampered digests and unsafe patch paths before queue admission" do
    expect { submit(patch_sha256: "0" * 64) }.not_to change(AgentRun, :count)
    traversal = patch.gsub("lib/example.rb", "../secret")
    expect { submit(patch: traversal, patch_sha256: Digest::SHA256.hexdigest(traversal)) }.not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects file headers that do not match the declared patch path" do
    mismatched = patch.sub("--- a/lib/example.rb", "--- a/config/master.key")
    redirected = patch.sub("--- a/lib/example.rb",
      "rename from config/master.key\nrename to lib/example.rb\n--- a/lib/example.rb")

    expect { submit(patch: mismatched, patch_sha256: Digest::SHA256.hexdigest(mismatched)) }
      .not_to change(AgentRun, :count)
    expect { submit(patch: redirected, patch_sha256: Digest::SHA256.hexdigest(redirected)) }
      .not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects traditional diff entries appended to a declared patch section" do
    mixed_format = patch + <<~PATCH
      --- a/config/master.key
      +++ b/config/master.key
      @@ -1 +1 @@
      -secret
      +replaced
    PATCH

    expect { submit(patch: mixed_format, patch_sha256: Digest::SHA256.hexdigest(mixed_format)) }
      .not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects credential-bearing paths at any directory depth" do
    [ "config/secrets.yml", "config/credentials/production.yml.enc", "config/production.key",
      "secrets/service_account.pem", "config/.env" ].each do |path|
      unsafe_patch = patch.gsub("lib/example.rb", path)

      expect { submit(patch: unsafe_patch, patch_sha256: Digest::SHA256.hexdigest(unsafe_patch)) }
        .not_to change(AgentRun, :count)
    end
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects a gitlink the applied snapshot would not materialize" do
    gitlink = <<~PATCH
      diff --git a/vendor/dependency b/vendor/dependency
      new file mode 160000
      index 0000000..1234567
      --- /dev/null
      +++ b/vendor/dependency
      @@ -0,0 +1 @@
      +Subproject commit 1234567890123456789012345678901234567890
    PATCH

    expect { submit(patch: gitlink, patch_sha256: Digest::SHA256.hexdigest(gitlink)) }
      .not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects a gitlink declared only by the index mode" do
    gitlink = <<~PATCH
      diff --git a/vendor/dependency b/vendor/dependency
      index 1111111..2222222 160000
      --- a/vendor/dependency
      +++ b/vendor/dependency
      @@ -1 +1 @@
      -Subproject commit 1111111111111111111111111111111111111111
      +Subproject commit 2222222222222222222222222222222222222222
    PATCH

    expect { submit(patch: gitlink, patch_sha256: Digest::SHA256.hexdigest(gitlink)) }
      .not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects a symlink the applied snapshot would not materialize" do
    symlink = <<~PATCH
      diff --git a/lib/example.rb b/lib/example.rb
      new file mode 120000
      index 0000000..1234567
      --- /dev/null
      +++ b/lib/example.rb
      @@ -0,0 +1 @@
      +/etc/passwd
    PATCH

    expect { submit(patch: symlink, patch_sha256: Digest::SHA256.hexdigest(symlink)) }
      .not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "accepts a regular executable file the applied snapshot materializes" do
    executable = <<~PATCH
      diff --git a/bin/tool b/bin/tool
      new file mode 100755
      index 0000000..1234567
      --- /dev/null
      +++ b/bin/tool
      @@ -0,0 +1 @@
      +#!/bin/sh
    PATCH

    result = nil
    expect { result = submit(patch: executable, patch_sha256: Digest::SHA256.hexdigest(executable)) }
      .to change(AgentRun, :count).by(1)

    expect(result).to be_success
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "stores a compatible prepared image selection where provisioning can enforce it" do
    FeatureFlags.enable!(:prepared_review_dependencies, project:)
    build = create(:review_dependency_build, project:, status: "succeeded",
      receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" })
    image = create(:agent_image, :arm64, account: project.account,
      provenance: { "review_dependencies" => build.manifest })
    build.update!(agent_image: image)

    result = submit(prepared_image_id: image.id)

    selection = result.agent_run.external_metadata.fetch(ReviewDependencyImages::Selection::KEY)
    expect(selection).to include("agent_image_id" => image.id, "selection_mode" => "local_snapshot")
    expect(result.agent_run.external_metadata.fetch(TechnicalPrerequisites::RECIPE_KEY))
      .not_to have_key(ReviewDependencyImages::Selection::KEY)
    expect(ReviewDependencyImages::Selection.current!(result.agent_run)).to eq(selection)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "reports why a prepared image is incompatible with the snapshot" do
    FeatureFlags.enable!(:prepared_review_dependencies, project:)
    build = create(:review_dependency_build, project:, status: "succeeded", source_revision: "b" * 40,
      receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" })
    image = create(:agent_image, :arm64, account: project.account,
      provenance: { "review_dependencies" => build.manifest })
    build.update!(agent_image: image)

    revision_mismatch = submit(prepared_image_id: image.id)
    build.update!(source_revision: "a" * 40)
    manifest_patch = patch.gsub("lib/example.rb", "Gemfile")
    dependency_mismatch = submit(patch: manifest_patch, patch_sha256: Digest::SHA256.hexdigest(manifest_patch),
      prepared_image_id: image.id)

    expect(revision_mismatch.message).to eq("Prepared image parent revision is incompatible")
    expect(dependency_mismatch.message).to eq("Prepared dependency inputs changed")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "accepts equivalent uppercase parent revisions for prepared images" do
    FeatureFlags.enable!(:prepared_review_dependencies, project:)
    build = create(:review_dependency_build, project:, status: "succeeded", source_revision: "a" * 40,
      receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" })
    image = create(:agent_image, :arm64, account: project.account,
      provenance: { "review_dependencies" => build.manifest })
    build.update!(agent_image: image)

    result = submit(parent_revision: "A" * 40, prepared_image_id: image.id)

    expect(result).to be_success
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "uses the generic compatibility message when prepared dependencies are disabled" do
    result = submit(prepared_image_id: SecureRandom.uuid)

    expect(result.message).to eq("The prepared environment is not compatible with this local snapshot.")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects an operator outside the project tenant" do
    expect { submit(actor: create(:user, account: create(:account))) }.not_to change(AgentRun, :count)
  end
end
