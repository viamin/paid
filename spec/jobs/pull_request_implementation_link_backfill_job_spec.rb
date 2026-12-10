# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe PullRequestImplementationLinkBackfillJob do
  let(:project) { create(:project) }
  let(:client) { instance_double(GithubClient) }

  def github_pull_request(pull_request)
    OpenStruct.new(
      id: pull_request.github_issue_id, number: 42, title: pull_request.title, body: "Closes #12",
      html_url: pull_request.github_url, state: "open", labels: [], state_reason: nil,
      pull_request: OpenStruct.new(html_url: pull_request.github_url),
      user: OpenStruct.new(login: "maintainer"), created_at: pull_request.created_at, updated_at: Time.current
    )
  end

  it "reconciles persisted open pull requests that predate implementation links" do # @spec PRIORITY-LABEL-SYNC-006
    source = create(:issue, project:, github_number: 12, labels: [ "P1" ])
    pull_request = create(:issue, :pull_request, project:, github_number: 42, body: "old body")
    allow(GithubClient).to receive(:new).and_return(client)
    allow(client).to receive(:issue).with(project.full_name, 42).and_return(github_pull_request(pull_request))
    allow(client).to receive(:pull_request_closing_issue_references).and_return([])
    allow(client).to receive(:add_labels_to_issue)

    described_class.perform_now(project_id: project.id)

    expect(pull_request.reload.implementation_issues).to contain_exactly(source)
    expect(pull_request.labels).to include("P1")
  end

  it "enqueues one tenant-scoped pass per active project" do
    project

    expect { described_class.perform_now }
      .to have_enqueued_job(described_class).with(project_id: project.id)
  end

  it "fetches pull requests from the repository the project reads work items from" do # @spec PRIORITY-LABEL-SYNC-006
    project.update!(pr_target: "upstream", upstream_full_name: "upstream/repo",
      auto_add_labels_enabled: false, inherit_priority_labels: false, auto_fix_merge_conflicts: false)
    source = create(:issue, project:, github_number: 12, labels: [ "P1" ])
    pull_request = create(:issue, :pull_request, project:, github_number: 42, body: "old body")
    allow(GithubClient).to receive(:new).and_return(client)
    allow(client).to receive(:issue).with("upstream/repo", 42).and_return(github_pull_request(pull_request))
    allow(client).to receive(:pull_request_closing_issue_references).and_return([])
    allow(client).to receive(:add_labels_to_issue)

    described_class.perform_now(project_id: project.id)

    expect(client).to have_received(:issue).with("upstream/repo", 42)
    expect(pull_request.reload.implementation_issues).to contain_exactly(source)
  end
end
