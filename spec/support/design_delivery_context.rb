# frozen_string_literal: true

RSpec.shared_context "with design delivery" do
  let(:owner) { create(:user, :owner) }
  let(:project) { create(:project, account: owner.account, created_by: owner, auto_merge_mode: "off", review_settings: { "enabled" => false }) }
  let(:issue) { create(:issue, project:, body: "Deliver the design document.") }
  let(:pull_request) { create(:issue, :pull_request, project:, body: "Tracks #152", pr_review_phase: "ready") }
  let(:head) { "a" * 40 }
  let(:merged_sha) { "c" * 40 }
  let(:client) { instance_double(GithubClient) }
  let(:pr) do
    OpenStruct.new(number: pull_request.github_number, head: OpenStruct.new(sha: head),
      base: OpenStruct.new(ref: "main", repo: OpenStruct.new(id: project.github_id)),
      state: "open", merged: false, mergeable: true, draft: false,
      merge_commit_sha: merged_sha, user: OpenStruct.new(login: "author"), labels: [], body: "Tracks #152")
  end
  let(:authorization) do
    DesignDeliveries::Authorize.call(issue:, pull_request:, actor: owner, head_sha: head,
      intent_revision: PartialCloseouts::Assessment.intent_revision_for(issue),
      criteria: [ "Deliver the design document." ], client:)
  end

  before do
    allow(client).to receive_messages(pull_request: pr, pull_request_reviews: [], review_threads: [],
      check_runs_for_ref: [ { name: "ci", conclusion: "success" } ], workflow_runs_for_sha: [],
      issue_comments: [], recent_issue_comments: [],
      issue: OpenStruct.new(title: issue.title, body: issue.body, state: "open"),
      commit: OpenStruct.new(commit: OpenStruct.new(committer: OpenStruct.new(date: 1.hour.ago))))
    allow(client).to receive(:merge_pull_request) do
      pr.merged = true
      pr.state = "closed"
      OpenStruct.new(merged: true, sha: merged_sha)
    end
    allow(client).to receive(:update_issue).and_return(OpenStruct.new(state: "closed"))
  end

  def execute
    described_class.call(authorization:, client:)
  end

  def complete_audit(unmet: nil)
    run = issue.agent_runs.find_by!(goal: "analyze_issue")
    run.continuation_request.update!(status: "consumed")
    criteria = authorization.reviewed_scope.map do |criterion|
      { "criterion" => criterion, "state" => criterion == unmet ? "unmet" : "satisfied",
        "evidence" => [ { "label" => "Merged design", "url" => "https://github.com/#{project.full_name}/blob/#{merged_sha}/design.md" } ] }
    end
    inventory = criteria.map { |criterion| { "id" => criterion["criterion"], "criterion" => criterion["criterion"] } }
    assessment = PartialCloseouts::Assessment.snapshot(run,
      { "criterion_inventory" => inventory, "criteria" => criteria, "gaps" => [],
        "criterion_inventory_source_revision" => authorization.intent_revision })
    run.update!(status: "completed", completed_at: Time.current, reconciliation: { "assessment" => assessment })
  end
end
