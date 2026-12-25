# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Ci::StagePolicy do
  let(:project) { create(:project, review_settings: {}) }
  let(:stale_project) { Project.find(project.id) }
  let(:client) { instance_double(GithubClient) }
  let(:pr) { OpenStruct.new(draft: false, head: OpenStruct.new(sha: "head")) }
  let(:provider) { Automation::Providers::Github::RepositoryProvider.new(stale_project, client: client) }

  before do
    stale_project
    project.update!(review_settings: { "ci_stages" => { "ready_checks" => [ "Ready CI" ] } })
    allow(client).to receive_messages(pull_request: pr, check_runs_for_ref: [], workflow_runs_for_sha: [],
      merge_pull_request: OpenStruct.new(merged: true, sha: "merged", message: "merged"))
  end

  # @spec STAGED-CI-003
  it "blocks a provider merge when staged policy was enabled after its project loaded" do
    expect { provider.merge_pull_request(repo: stale_project.full_name, number: 42, method: :squash, expected_head_sha: "head") }
      .to raise_error(Automation::Providers::RepositoryProvider::ProviderError, /Ready CI/)
    expect(client).not_to have_received(:merge_pull_request)
  end

  # @spec STAGED-CI-003
  it "blocks the shared merge verifier when its project has stale empty policy" do
    expect(described_class.merge_ready?(project: stale_project, client: client, pr_data: pr)).to be(false)
  end

  # @spec STAGED-CI-003
  it "does not use legacy status fallback after policy was enabled" do
    harness = Class.new do
      include CiStatusVerification

      def ci_log_component = "policy_freshness"
    end.new
    allow(client).to receive(:check_runs_for_ref).and_raise(GithubClient::ApiError.new("forbidden", status: 403))
    allow(client).to receive(:combined_status).and_return(state: "success", total_count: 1)

    expect(harness.send(:all_checks_green?, client, stale_project, pr)).to be(false)
  end

  # @spec STAGED-CI-003
  it "blocks a release merge after policy was enabled" do
    expect(client).not_to receive(:merge_pull_request)
    AutoReleaseEvaluationJob.new.send(:merge_release_pr, client, stale_project, OpenStruct.new(pr_number: 42))
  end

  context "when the repository changed after the project loaded" do
    let(:project) { create(:project, review_settings: { "ci_stages" => { "ready_checks" => [ "Ready CI" ] } }) }

    before do
      project.update!(repo: "moved-repository", review_settings: {})
      allow(client).to receive_messages(
        check_runs_for_ref: [ { id: 1, name: "Ready CI", status: "completed", conclusion: "success", app_slug: "github-actions", head_sha: "head", workflow_run_id: 22 } ],
        workflow_runs_for_sha: [ { id: 22, workflow_id: 1, head_sha: "head", status: "completed", conclusion: "success" } ]
      )
    end

    # @spec STAGED-CI-003
    it "does not merge the previously observed repository" do
      expect { provider.merge_pull_request(repo: stale_project.full_name, number: 42, method: :squash, expected_head_sha: "head") }
        .to raise_error(Automation::Providers::RepositoryProvider::ProviderError, /Ready CI/)
      expect(client).not_to have_received(:merge_pull_request)
    end
  end
end
