# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe TechnicalPrerequisites::StartLocalSnapshotValidation do
  let(:project) { create(:project, owner: "viamin", repo: "paid") }
  let(:issue) { create(:issue, project:) }
  let(:actor) { create(:user, :owner, account: project.account) }
  let(:requirement) { create(:pre_commit_requirement, project:, account: project.account, run_before_commit: false) }
  let(:patch) { "diff --git a/lib/example.rb b/lib/example.rb\n--- a/lib/example.rb\n+++ b/lib/example.rb\n@@ -1 +1 @@\n-old\n+new\n" }
  let(:dependency_contents) { { "Gemfile" => "source 'https://rubygems.org'\n", "Gemfile.lock" => "" } }

  before do
    allow(project.client).to receive(:commit).and_return(OpenStruct.new(sha: "a" * 40))
    allow(project.client).to receive(:contents).with(project.full_name, path: "vendor", ref: anything).and_return([])
    allow(project.client).to receive(:file_content) do |_repository, path:, ref:|
      raise GithubClient::NotFoundError if path == "bin/install-temporal-build-tools"

      dependency_contents.fetch(path)
    end
    stub_request(:get, %r{\Ahttps://api\.github\.com/repos/viamin/paid/contents/}).to_return do |request|
      path = request.uri.path.delete_prefix("/repos/viamin/paid/contents/")
      if path == "vendor"
        { status: 200, body: "[]", headers: { "Content-Type" => "application/json" } }
      elsif path == "bin/install-temporal-build-tools"
        { status: 404, body: "{}", headers: { "Content-Type" => "application/json" } }
      else
        content = Base64.strict_encode64(dependency_contents.fetch(path))
        { status: 200, body: { content: }.to_json, headers: { "Content-Type" => "application/json" } }
      end
    end
  end

  def submit(**overrides)
    described_class.call(**{ project:, issue:, actor:, requirement:, parent_revision: "a" * 40,
      patch:, patch_sha256: Digest::SHA256.hexdigest(patch), criterion: "Private repair QA" }.merge(overrides))
  end

  def prepared_image(source_revision: "a" * 40)
    inputs = dependency_contents.transform_values { |content| Digest::SHA256.hexdigest(content) }
    manifest = attributes_for(:review_dependency_build, project:).fetch(:manifest).merge("inputs" => inputs)
    build = create(:review_dependency_build, project:, status: "succeeded", source_revision:, manifest:,
      receipt: { "cleanup_verified" => true, "build_exit_code" => 0, "local_image_id" => "sha256:#{'a' * 64}" })
    image = create(:agent_image, :arm64, account: project.account,
      provenance: { "review_dependencies" => build.manifest })
    build.update!(agent_image: image)
    image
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
  it "rejects paths with components git would normalize" do
    [ "config//secrets.yml", "config/./secrets.yml" ].each do |path|
      normalized = patch.gsub("lib/example.rb", path)

      expect { submit(patch: normalized, patch_sha256: Digest::SHA256.hexdigest(normalized)) }
        .not_to change(AgentRun, :count)
    end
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
  it "rejects a hunk body that does not match its declared line counts" do
    over_counted = <<~PATCH
      diff --git a/lib/new.rb b/lib/new.rb
      new file mode 100644
      --- /dev/null
      +++ b/lib/new.rb
      @@ -0,0 +1,3 @@
      +a
      +b
      --- a/config/master.key
      +++ b/config/master.key
      @@ -1 +1 @@
      -secret
      +replaced
    PATCH

    expect { submit(patch: over_counted, patch_sha256: Digest::SHA256.hexdigest(over_counted)) }
      .not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects a hunk body without a changed line" do
    unchanged = <<~PATCH
      diff --git a/lib/example.rb b/lib/example.rb
      --- a/lib/example.rb
      +++ b/lib/example.rb
      @@ -1,2 +1,2 @@
       first
       second
    PATCH

    expect { submit(patch: unchanged, patch_sha256: Digest::SHA256.hexdigest(unchanged)) }
      .not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects a new hunk header inside an incomplete hunk body" do
    reopened = <<~PATCH
      diff --git a/lib/example.rb b/lib/example.rb
      --- a/lib/example.rb
      +++ b/lib/example.rb
      @@ -1,4 +1,4 @@
       ctx
      +a
      +b
      --- a/config/master.key
      +++ b/config/master.key
      @@ -1 +1 @@
      -secret
      +replaced
    PATCH

    expect { submit(patch: reopened, patch_sha256: Digest::SHA256.hexdigest(reopened)) }
      .not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects traditional entries concealed by empty context lines" do
    concealed = <<~PATCH
      diff --git a/lib/example.rb b/lib/example.rb
      --- a/lib/example.rb
      +++ b/lib/example.rb
      @@ -1,3 +1,3 @@
       ctx

      -old
      +new

      --- a/config/master.key
      +++ b/config/master.key
      @@ -1 +1 @@
      -secret
      +replaced
    PATCH

    expect { submit(patch: concealed, patch_sha256: Digest::SHA256.hexdigest(concealed)) }
      .not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects a patch truncated inside its hunk body" do
    truncated = <<~PATCH
      diff --git a/lib/new.rb b/lib/new.rb
      new file mode 100644
      --- /dev/null
      +++ b/lib/new.rb
      @@ -0,0 +1,5 @@
      +a
      +b
    PATCH

    expect { submit(patch: truncated, patch_sha256: Digest::SHA256.hexdigest(truncated)) }
      .not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects credential-bearing paths at any directory depth" do
    [ "config/secrets.yml", "config/credentials/production.yml.enc", "config/production.key",
      "secrets/service_account.pem", "config/.env", ".env/production", "config/.env/production" ].each do |path|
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
  it "rejects a regular file that becomes a symlink through mode lines" do
    retargeted = <<~PATCH
      diff --git a/lib/example.rb b/lib/example.rb
      old mode 100644
      new mode 120000
      --- a/lib/example.rb
      +++ b/lib/example.rb
      @@ -1 +1 @@
      -old
      +/etc/passwd
    PATCH

    expect { submit(patch: retargeted, patch_sha256: Digest::SHA256.hexdigest(retargeted)) }
      .not_to change(AgentRun, :count)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects binary and copy patch content" do
    binary = patch + "GIT binary patch\nliteral 5\nzcmZQ\n"
    copied = patch.sub("--- a/lib/example.rb", "copy from lib/origin.rb\ncopy to lib/example.rb\n--- a/lib/example.rb")

    [ binary, copied ].each do |unsafe|
      expect { submit(patch: unsafe, patch_sha256: Digest::SHA256.hexdigest(unsafe)) }
        .not_to change(AgentRun, :count)
    end
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects oversized patches" do
    oversized = patch + "x" * described_class::MAX_PATCH_BYTES

    expect { submit(patch: oversized, patch_sha256: Digest::SHA256.hexdigest(oversized)) }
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
  it "accepts headerless regular-file changes" do
    patches = {
      "bin/tool" => "diff --git a/bin/tool b/bin/tool\nold mode 100644\nnew mode 100755\n",
      "tmp/empty" => "diff --git a/tmp/empty b/tmp/empty\ndeleted file mode 100644\nindex e69de29..0000000\n"
    }

    patches.each do |path, headerless_patch|
      result = nil
      snapshot_issue = create(:issue, project:)
      expect {
        result = submit(issue: snapshot_issue, patch: headerless_patch,
          patch_sha256: Digest::SHA256.hexdigest(headerless_patch))
      }
        .to change(AgentRun, :count).by(1)

      expect(result).to be_success
      recipe = result.agent_run.external_metadata.fetch(TechnicalPrerequisites::RECIPE_KEY)
      expect(recipe.fetch("tested_files")).to eq([ path ])
    end
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "accepts a multi-hunk patch for the declared path" do
    multi_hunk = <<~PATCH
      diff --git a/lib/example.rb b/lib/example.rb
      --- a/lib/example.rb
      +++ b/lib/example.rb
      @@ -1 +1 @@
      -old
      +new
      @@ -3 +3 @@
      -third
      +changed
    PATCH

    result = nil
    expect { result = submit(patch: multi_hunk, patch_sha256: Digest::SHA256.hexdigest(multi_hunk)) }
      .to change(AgentRun, :count).by(1)

    expect(result).to be_success
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "accepts a hunk body with a no-newline marker" do
    no_newline = <<~'PATCH'
      diff --git a/lib/example.rb b/lib/example.rb
      --- a/lib/example.rb
      +++ b/lib/example.rb
      @@ -1 +1 @@
      -old
      \ No newline at end of file
      +new
    PATCH

    result = nil
    expect { result = submit(patch: no_newline, patch_sha256: Digest::SHA256.hexdigest(no_newline)) }
      .to change(AgentRun, :count).by(1)

    expect(result).to be_success
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "stores a compatible prepared image selection where provisioning can enforce it" do
    FeatureFlags.enable!(:prepared_review_dependencies, project:)
    image = prepared_image

    result = submit(prepared_image_id: image.id)

    selection = result.agent_run.external_metadata.fetch(ReviewDependencyImages::Selection::KEY)
    expect(selection).to include("agent_image_id" => image.id, "selection_mode" => "local_snapshot")
    expect(result.agent_run.external_metadata.fetch(TechnicalPrerequisites::RECIPE_KEY))
      .not_to have_key(ReviewDependencyImages::Selection::KEY)
    expect(ReviewDependencyImages::Selection.current!(result.agent_run)).to eq(selection)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "accepts a cross-revision prepared image when dependency inputs match" do
    FeatureFlags.enable!(:prepared_review_dependencies, project:)
    image = prepared_image(source_revision: "b" * 40)

    result = submit(prepared_image_id: image.id)

    expect(result).to be_success
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects a prepared image when parent dependency inputs changed" do
    FeatureFlags.enable!(:prepared_review_dependencies, project:)
    image = prepared_image(source_revision: "b" * 40)
    dependency_contents["Gemfile"] = "source 'https://example.test'\n"

    result = submit(prepared_image_id: image.id)

    expect(result.message).to eq("Prepared dependency inputs do not match the snapshot parent")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "reports unavailable prepared inputs when the repository transport fails" do
    FeatureFlags.enable!(:prepared_review_dependencies, project:)
    image = prepared_image
    allow(project.client).to receive(:file_content).and_raise(Faraday::ConnectionFailed, "upstream unavailable")

    result = submit(prepared_image_id: image.id)

    expect(result.message).to eq("Prepared dependency inputs are unavailable for the snapshot parent")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects a prepared image when the patch changes dependency inputs" do
    FeatureFlags.enable!(:prepared_review_dependencies, project:)
    image = prepared_image
    manifest_patch = patch.gsub("lib/example.rb", "Gemfile")
    result = submit(patch: manifest_patch, patch_sha256: Digest::SHA256.hexdigest(manifest_patch),
      prepared_image_id: image.id)

    expect(result.message).to eq("Prepared dependency inputs changed")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "accepts equivalent uppercase parent revisions for prepared images" do
    FeatureFlags.enable!(:prepared_review_dependencies, project:)
    image = prepared_image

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

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects a parent revision that does not resolve in this project's repository" do
    allow(project.client).to receive(:commit).and_raise(GithubClient::NotFoundError)

    result = nil
    expect { result = submit(parent_revision: "b" * 40) }.not_to change(AgentRun, :count)

    expect(result).not_to be_success
    expect(result.message).to eq("The parent revision is not available in this project's repository.")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects a parent revision when repository resolution is unavailable" do
    allow(project.client).to receive(:commit).and_raise(GithubClient::Error, "upstream unavailable")

    result = submit

    expect(result).not_to be_success
    expect(result.message).to eq("The parent revision is not available in this project's repository.")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects a parent revision that resolves to a different commit" do
    allow(project.client).to receive(:commit).and_return(OpenStruct.new(sha: "b" * 40))

    result = nil
    expect { result = submit }.not_to change(AgentRun, :count)

    expect(result).not_to be_success
    expect(result.message).to eq("The parent revision is not available in this project's repository.")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "resolves an uppercase parent revision through the repository revision" do
    expect(project.client).to receive(:commit).with(project.full_name, "a" * 40).and_return(OpenStruct.new(sha: "a" * 40))

    result = submit(parent_revision: "A" * 40)

    expect(result).to be_success
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "rejects a parent revision when the project credential cannot be minted" do
    account = create(:account)
    installation = create(:github_installation, account:)
    suspended_project = create(:project, :with_github_installation, account:, github_installation: installation)
    owner = create(:user, :owner, account:)
    requirement = create(:pre_commit_requirement, project: suspended_project, account:, run_before_commit: false)
    installation.update!(suspended_at: Time.current)

    result = nil
    expect {
      result = submit(project: suspended_project, actor: owner, requirement:,
        issue: create(:issue, project: suspended_project))
    }.not_to change(AgentRun, :count)

    expect(suspended_project.client).to be_nil
    expect(result).not_to be_success
    expect(result.message).to eq("The parent revision is not available in this project's repository.")
  end
end
