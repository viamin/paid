# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe DesignDeliveries::VerifyMerge do
  let(:project) { create(:project, auto_merge_mode: "off", review_settings: { "enabled" => false }) }
  let(:issue) { create(:issue, :pull_request, project:, pr_review_phase: "ready") }
  let(:client) { instance_double(GithubClient) }
  let(:head) { "a" * 40 }
  let(:pr) do
    OpenStruct.new(number: issue.github_number, head: OpenStruct.new(sha: head),
      base: OpenStruct.new(ref: "main"), state: "open", mergeable: true, draft: false,
      user: OpenStruct.new(login: "author"), labels: [], body: "Tracks #152")
  end

  before do
    allow(client).to receive_messages(pull_request: pr, pull_request_reviews: [], review_threads: [],
      check_runs_for_ref: [ { name: "ci", conclusion: "success" } ], workflow_runs_for_sha: [],
      issue_comments: [], recent_issue_comments: [],
      commit: OpenStruct.new(commit: OpenStruct.new(committer: OpenStruct.new(date: 1.hour.ago))))
  end

  def verify
    described_class.new(project:, client:, issue:, logger: Rails.logger).call(head_sha: head)
  end

  # @spec AUTO-MERGE-024
  it "rechecks normal merge signals for an explicitly approved head with project auto-merge off" do
    expect(verify).to be(true)
  end

  # @spec AUTO-MERGE-024
  it "refuses changed heads" do
    pr.head.sha = "b" * 40
    expect(verify).to be(false)
  end

  # @spec AUTO-MERGE-024
  it "refuses failed checks" do
    allow(client).to receive(:check_runs_for_ref).and_return([ { name: "ci", conclusion: "failure" } ])
    expect(verify).to be(false)
  end

  # @spec AUTO-MERGE-024
  it "preserves a freshly observed review hold" do
    pr.labels = [ OpenStruct.new(name: "paid-hold-review") ]
    expect(verify).to be(false)
  end

  # @spec AUTO-MERGE-024
  it "refuses unavailable checks" do
    allow(client).to receive(:check_runs_for_ref).and_raise(GithubClient::Error, "unavailable")
    expect(verify).to be(false)
  end

  # @spec AUTO-MERGE-024
  it "uses the exact-head Paid decision for owner freshness without inventing a GitHub review" do
    project.update!(owner_reviewer_login: "viamin")
    allow(client).to receive_messages(pull_request_reviews: [
      { id: 123, user_login: "viamin", state: "APPROVED", body: "", submitted_at: 2.hours.ago, commit_id: "b" * 40 }
    ], ref: OpenStruct.new(object: OpenStruct.new(sha: "base")), compare: OpenStruct.new(status: "diverged"))
    expect(verify).to be(true)
  end
end
