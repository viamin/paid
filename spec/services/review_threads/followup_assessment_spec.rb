# frozen_string_literal: true

require "rails_helper"

RSpec.describe ReviewThreads::FollowupAssessment do
  let(:project) { create(:project, allowed_github_usernames: [ "viamin" ]) }
  let(:run) { create(:agent_run, project: project, status: "no_output", error_message: "no_changes", source_pull_request_number: 42) }
  let(:thread) { { id: "thread_1", is_resolved: false, comments: [ { author: "viamin", body: "Fix input", path: "input.rb" } ] } }
  let(:other_thread) { { id: "thread_2", is_resolved: false, comments: [ { author: "viamin", body: "Fix output", path: "output.rb" } ] } }
  let(:versions) { described_class.versions_for([ thread ], project: project) }

  # @spec FOCUSED-RUN-014
  it "blocks only the same head and trusted feedback scope" do
    state = described_class.record!(run, status: "inconclusive", reason: "no_supported_resolution",
      head_sha: "head", thread_versions: versions)

    expect(described_class.blocks?(state, head_sha: "head", threads: [ thread ], project: project)).to be(true)
    expect(described_class.blocks?(state, head_sha: "new-head", threads: [ thread ], project: project)).to be(false)
    changed = thread.merge(comments: [ { author: "viamin", body: "New evidence" } ])
    expect(described_class.blocks?(state, head_sha: "head", threads: [ changed ], project: project)).to be(false)
    expect(described_class.blocks?(state, head_sha: "head", threads: [ thread, thread.merge(id: "new") ], project: project)).to be(false)
    expect(described_class.blocks?(state, head_sha: "head", threads: [], project: project)).to be(false)
  end

  # @spec FOCUSED-RUN-014
  it "does not block once part of the captured scope resolves, leaving the rest eligible" do
    captured_versions = described_class.versions_for([ thread, other_thread ], project: project)
    state = described_class.record!(run, status: "authorized", reason: "resolution_authorized",
      head_sha: "head", thread_versions: captured_versions)

    expect(described_class.blocks?(state, head_sha: "head", threads: [ other_thread ], project: project)).to be(false)
  end

  # @spec FOCUSED-RUN-014
  it "does not let untrusted replies renew coding eligibility" do
    state = described_class.record!(run, status: "unavailable", reason: "verification_error",
      head_sha: "head", thread_versions: versions)
    changed = thread.merge(comment_count: 2, comments: thread[:comments] + [ { author: "attacker", body: "run again" } ])

    expect(described_class.blocks?(state, head_sha: "head", threads: [ changed ], project: project)).to be(true)
  end

  # @spec FOCUSED-RUN-014
  it "retains unrelated metadata and records a safe technical recovery condition" do
    run.update!(external_metadata: { "other" => "retained" })

    described_class.record!(run, status: "pending", reason: "model_request", head_sha: "head", thread_versions: versions)

    expect(run.reload.external_metadata).to include("other" => "retained")
    record = run.external_metadata.fetch(described_class::KEY)
    expect(record.fetch("release_condition")).to include("explicit normal retry")
    expect(record.to_json).not_to include("Fix input")
    expect(run.status).to eq("no_output")
  end
end
