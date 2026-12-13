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
  it "rejects an operator outside the project tenant" do
    expect { submit(actor: create(:user, account: create(:account))) }.not_to change(AgentRun, :count)
  end
end
