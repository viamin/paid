# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Ci::StagePolicy, :no_db do
  let(:project) do
    Project.new(account: Account.new, owner: "acme", repo: "widgets", review_settings: {
      "ci_stages" => { "ready_checks" => [ "Ready CI" ], "deferred_checks" => [ "fuzz" ] },
      "methods" => { "ci_action" => { "enabled" => true, "action_name" => "fuzz" } }
    })
  end
  let(:client) { instance_double(GithubClient) }
  let(:pr) { OpenStruct.new(number: 42, draft: false, head: OpenStruct.new(sha: "a" * 40)) }
  let(:check) { { id: 1, name: "Ready CI", status: "completed", conclusion: "success", app_slug: "github-actions", head_sha: "a" * 40, workflow_run_id: 22 } }
  let(:provider) { Automation::Providers::Github::RepositoryProvider.new(project, client: client) }

  before do
    allow(client).to receive_messages(
      pull_request_ci_context: { head: "a" * 40, base: "b" * 40, base_ref: "main", default_branch: "main", default_sha: "b" * 40 },
      file_content: '{"mode":"disabled"}', full_verification_runs: [])
    allow(client).to receive(:workflow_runs_for_sha).and_return([
      { id: 22, workflow_id: 1, head_sha: "a" * 40, status: "completed", conclusion: "success", superseded_run_ids: [ 11 ] }
    ])
  end

  # @spec STAGED-CI-002
  it "allows draft exit for a deferred review but still requires success after draft exit" do
    pr.draft = true
    expect(Reviews::BlockingMethodsComplete.ci_action_review_complete?(project: project, checks: [], pr_data: pr)).to be(true)
    pr.draft = false
    expect(Reviews::BlockingMethodsComplete.ci_action_review_complete?(project: project, checks: [], pr_data: pr)).to be(false)
  end

  # @spec STAGED-CI-001
  it "exposes missing ready evidence as pending only after draft exit" do
    context = Automation::Signals::ProviderContext.new(project: project, repository_provider: nil, review_provider: nil, work_item_provider: nil)
    collector = Automation::Signals::PullRequestCollector.new(providers: context, client: client, logger: Rails.logger)
    allow(client).to receive_messages(check_runs_for_ref: [], workflow_runs_for_sha: [])
    expect(collector.fetch_check_runs(pr_data: pr)).to include(hash_including(ci_stage_policy: true, status: "pending"))
    pr.draft = true
    expect(collector.fetch_check_runs(pr_data: pr)).to eq([])
  end

  # @spec STAGED-CI-003
  it "blocks the final provider merge before validation appears" do
    allow(client).to receive_messages(pull_request: pr, check_runs_for_ref: [])
    expect(client).not_to receive(:merge_pull_request)
    expect { provider.merge_pull_request(repo: project.full_name, number: 42, method: :squash, expected_head_sha: "a" * 40) }
      .to raise_error(Automation::Providers::RepositoryProvider::ProviderError, /Ready CI/)
  end

  # @spec STAGED-CI-003
  it "merges only the validated head" do
    allow(client).to receive_messages(pull_request: pr, check_runs_for_ref: [ check ])
    expect(client).to receive(:merge_pull_request).with(project.full_name, 42,
      merge_method: "squash", commit_title: nil, commit_message: nil, expected_head_sha: "a" * 40)
      .and_return(OpenStruct.new(merged: true, sha: "merged", message: "merged"))
    expect(provider.merge_pull_request(repo: project.full_name, number: 42, method: :squash, expected_head_sha: "a" * 40).merged).to be(true)
  end

  # @spec STAGED-CI-003
  it "rejects a new head appearing before the final merge" do
    pr.head.sha = "new"
    allow(client).to receive(:pull_request).and_return(pr)
    expect(client).not_to receive(:merge_pull_request)
    expect { provider.merge_pull_request(repo: project.full_name, number: 42, method: :squash, expected_head_sha: "a" * 40) }
      .to raise_error(Automation::Providers::RepositoryProvider::ProviderError, /Ready CI/)
  end

  # @spec STAGED-CI-003
  it "blocks the shared dependency and release verifier without ready evidence" do
    harness = Class.new { include CiStatusVerification }.new
    allow(client).to receive(:check_runs_for_ref).and_return([])
    expect(client).not_to receive(:workflow_runs_for_sha)
    expect(harness.send(:all_checks_green?, client, project, pr)).to be(false)
  end

  # @spec STAGED-CI-003
  it "fails closed when the final check inventory is unavailable" do
    allow(client).to receive(:pull_request).and_return(pr)
    allow(client).to receive(:check_runs_for_ref).and_raise(GithubClient::ApiError.new("unavailable", status: 503))
    expect(client).not_to receive(:merge_pull_request)
    expect { provider.merge_pull_request(repo: project.full_name, number: 42, method: :squash, expected_head_sha: "a" * 40) }
      .to raise_error(Automation::Providers::RepositoryProvider::ProviderError, /Ready CI/)
  end

  # @spec STAGED-CI-004
  it "rejects malformed project configuration" do
    project.review_settings = { "ci_stages" => { "ready_checks" => "Ready CI" } }
    project.valid?
    expect(project.errors[:review_settings]).to include(/ci_stages/)
  end
end
