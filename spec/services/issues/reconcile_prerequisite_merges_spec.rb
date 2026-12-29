# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe Issues::ReconcilePrerequisiteMerges do
  let(:project) { create(:project, auto_pick_enabled: true) }
  let(:source) { create(:issue, project:, paid_state: "completed") }
  let(:target) do
    create(:issue, :pull_request, project:, github_state: "closed", pr_review_phase: "draft",
      github_updated_at: 1.year.ago)
  end
  let(:client) { instance_double(GithubClient, rate_limit_remaining!: 100) }
  let(:payload) do
    OpenStruct.new(number: target.github_number, state: "closed", merged: true,
      merged_at: 1.year.ago, merge_commit_sha: "a" * 40,
      html_url: "https://github.com/#{project.full_name}/pull/#{target.github_number}",
      base: OpenStruct.new(repo: OpenStruct.new(full_name: project.full_name)))
  end

  before do
    create(:issue_dependency, issue: source, depends_on_issue: target)
    allow(client).to receive(:pull_request).with(project.full_name, target.github_number).and_return(payload)
  end

  def reconcile
    described_class.call(project:, client:)
  end

  # @spec GITHUB-SYNC-022 DEPENDENCY-DECLARATIONS-011 PARTIAL-CLOSEOUT-037
  it "repairs a historical merged prerequisite and admits only one normal audit without fulfilling source criteria" do
    create(:issue, :pull_request, project:, parent_issue: source, github_state: "closed", pr_review_phase: "merged")
    expect(PartialCloseouts::AutoAudit.call(issue: source).code).to eq(:blocked)

    expect(reconcile).to eq(1)

    expect(target.reload).to have_attributes(pr_review_phase: "merged", merged_commit_sha: "a" * 40, deployed_at: nil)
    expect(source.reload.blocking_issues).to be_empty
    audit = PartialCloseouts::AutoAudit.call(issue: source)
    expect(audit).to be_scheduled
    expect(audit.agent_run.goal).to eq("analyze_issue")
    expect(reconcile).to eq(0)
    expect(PartialCloseouts::AutoAudit.call(issue: source)).not_to be_scheduled
    expect(client).to have_received(:pull_request).once
    expect(source.reload.closeout_resolved_at).to be_nil
  end

  # @spec GITHUB-SYNC-022
  it "yields each processed target to the class-level call so activity heartbeats run" do
    yielded = []
    described_class.call(project:, client:) { |target| yielded << target }
    expect(yielded).to eq([ target ])
  end

  # @spec GITHUB-SYNC-022 DEPENDENCY-DECLARATIONS-011
  it "keeps a closed-unmerged target blocking and observes it again only after the cooldown" do
    payload.merged = false
    payload.merged_at = nil
    expect(reconcile).to eq(0)
    expect(reconcile).to eq(0)
    expect(source.reload.blocking_issues).to include(target)
    expect(client).to have_received(:pull_request).once
    travel 61.minutes do
      reconcile
    end
    expect(client).to have_received(:pull_request).twice
  end

  # @spec GITHUB-SYNC-022
  [ GithubClient::NotFoundError, GithubClient::AuthenticationError, GithubClient::ApiError ].each do |error_class|
    it "keeps unavailable data blocking for #{error_class}" do
      allow(client).to receive(:pull_request).and_raise(error_class, "unavailable")
      expect(reconcile).to eq(0)
      expect(reconcile).to eq(0)
      expect(target.reload.pr_review_phase).to eq("draft")
      expect(client).to have_received(:pull_request).once
    end
  end

  # @spec GITHUB-SYNC-022
  it "propagates rate limits without postponing the unobserved target" do
    allow(client).to receive(:rate_limit_remaining!).and_return(9)
    expect { reconcile }.to raise_error(GithubClient::RateLimitError)
    expect(client).not_to have_received(:pull_request)
    expect(target.reload.prerequisite_merge_checked_at).to be_nil
  end

  # @spec GITHUB-SYNC-022
  it "rejects a repository mismatch" do
    payload.base.repo.full_name = "other/repository"
    expect(reconcile).to eq(0)
    expect(target.reload.pr_review_phase).to eq("draft")
  end

  # @spec GITHUB-SYNC-022
  it "rejects a conflicting stored URL" do
    target.update!(github_html_url: "https://github.com/other/repository/pull/#{target.github_number}")
    expect(reconcile).to eq(0)
    expect(target.reload.pr_review_phase).to eq("draft")
  end

  # @spec GITHUB-SYNC-022
  it "rejects a different PR number" do
    payload.number += 1
    expect(reconcile).to eq(0)
    expect(target.reload.pr_review_phase).to eq("draft")
  end

  # @spec GITHUB-SYNC-022
  it "rejects incomplete or contradictory merge evidence" do
    payload.merge_commit_sha = nil
    expect(reconcile).to eq(0)
    expect(target.reload.pr_review_phase).to eq("draft")
  end

  # @spec GITHUB-SYNC-022
  it "does not scan unreferenced historical PRs or dependencies of closed sources" do
    source.update!(github_state: "closed")
    create(:issue, :pull_request, project:, github_state: "closed", pr_review_phase: "draft")
    expect(reconcile).to eq(0)
    expect(client).not_to have_received(:pull_request)
  end

  # @spec GITHUB-SYNC-022
  it "preserves deployment requirements after repairing merge metadata" do
    source.issue_dependencies.first.update!(requires_deployment: true)
    reconcile
    expect(source.reload.ready_to_work?).to be(false)
    expect(target.reload.deployed_at).to be_nil
  end

  # @spec GITHUB-SYNC-022
  it "deduplicates targets shared by multiple source edges" do
    create(:issue_dependency, issue: create(:issue, project:), depends_on_issue: target)
    expect(reconcile).to eq(1)
    expect(client).to have_received(:pull_request).once
  end

  # @spec GITHUB-SYNC-022
  it "resolves a qualified external edge only within the target account" do
    source.issue_dependencies.destroy_all
    other_project = create(:project, account: project.account)
    other_source = create(:issue, project: other_project)
    create(:issue_dependency, issue: other_source, depends_on_issue: nil, depends_on_owner: project.owner,
      depends_on_repo: project.repo, depends_on_number: target.github_number)
    expect(reconcile).to eq(1)
  end

  # @spec GITHUB-SYNC-022
  it "does not use another tenant's external reference to enroll a target" do
    source.issue_dependencies.destroy_all
    other_source = create(:issue)
    create(:issue_dependency, issue: other_source, depends_on_issue: nil, depends_on_owner: project.owner,
      depends_on_repo: project.repo, depends_on_number: target.github_number)
    expect(reconcile).to eq(0)
    expect(client).not_to have_received(:pull_request)
  end

  # @spec GITHUB-SYNC-022
  it "limits each pass and rotates past unavailable observations" do
    50.times do
      prerequisite = create(:issue, :pull_request, project:, github_state: "closed", pr_review_phase: "draft")
      create(:issue_dependency, issue: source, depends_on_issue: prerequisite)
    end
    allow(client).to receive(:pull_request).and_raise(GithubClient::NotFoundError)
    expect(reconcile).to eq(0)
    expect(client).to have_received(:pull_request).exactly(50).times
    expect(reconcile).to eq(0)
    expect(client).to have_received(:pull_request).exactly(51).times
  end

  # @spec GITHUB-SYNC-022
  it "does not enroll a target through a corrupt cross-tenant local edge" do
    other_source = create(:issue)
    source.issue_dependencies.first.update_columns(issue_id: other_source.id)
    expect(reconcile).to eq(0)
    expect(client).not_to have_received(:pull_request)
  end

  # @spec GITHUB-SYNC-022
  it "refreshes a dependent project's projection after a verified cross-project merge" do
    other_project = create(:project, account: project.account)
    FeatureFlags.enable!(:partial_closeout_lane_read_model, project: other_project)
    other_source = create(:issue, project: other_project)
    create(:issue_dependency, issue: other_source, depends_on_issue: target)

    expect { reconcile }.to have_enqueued_job(RecomputePartialCloseoutProjectionJob).with(other_project.id)
  end

  # @spec GITHUB-SYNC-022
  it "requires an explicit merged flag even when a timestamp exists" do
    payload.merged = false
    expect(reconcile).to eq(0)
    expect(target.reload.pr_review_phase).to eq("draft")
  end

  # @spec GITHUB-SYNC-022
  it "rejects a merge revision conflicting with persisted evidence" do
    target.update!(merged_commit_sha: "b" * 40)
    expect(reconcile).to eq(0)
    expect(target.reload).to have_attributes(pr_review_phase: "draft", merged_commit_sha: "b" * 40)
  end

  # @spec GITHUB-SYNC-022
  it "does not turn a reopened PR into a verified closed prerequisite" do
    payload.state = "open"
    expect(reconcile).to eq(0)
    expect(target.reload.pr_review_phase).to eq("draft")
  end

  # @spec GITHUB-SYNC-022
  it "uses the configured upstream identity for a locally bound upstream target" do
    upstream_project = create(:project, :upstream_pr_target, account: project.account)
    target.update!(project: upstream_project, source: Issue::UPSTREAM_PULL_REQUEST_SOURCE)
    payload.base.repo.full_name = upstream_project.upstream_full_name
    payload.html_url = "https://github.com/#{upstream_project.upstream_full_name}/pull/#{target.github_number}"
    allow(client).to receive(:pull_request).with(upstream_project.upstream_full_name, target.github_number).and_return(payload)

    expect(described_class.call(project: upstream_project, client:)).to eq(1)
    expect(target.reload.pr_review_phase).to eq("merged")
  end

  # @spec GITHUB-SYNC-022
  it "does not use an upstream PR to satisfy a qualified fork reference with the same number" do
    upstream_project = create(:project, :upstream_pr_target, account: project.account)
    source.issue_dependencies.destroy_all
    target.update!(project: upstream_project, source: Issue::UPSTREAM_PULL_REQUEST_SOURCE)
    create(:issue_dependency, issue: source, depends_on_issue: nil, depends_on_owner: upstream_project.owner,
      depends_on_repo: upstream_project.repo, depends_on_number: target.github_number)

    expect(described_class.call(project: upstream_project, client:)).to eq(0)
    expect(client).not_to have_received(:pull_request)
  end

  # @spec GITHUB-SYNC-022
  it "defers the rest of the page when provider calls consume the time budget" do
    other_target = create(:issue, :pull_request, project:, github_state: "closed", pr_review_phase: "draft")
    create(:issue_dependency, issue: source, depends_on_issue: other_target)
    clock = Process.method(:clock_gettime)
    elapsed = 0
    allow(Process).to receive(:clock_gettime).and_call_original
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) do
      clock.call(Process::CLOCK_MONOTONIC) + elapsed
    end
    payload.merged = false
    allow(client).to receive(:pull_request) do
      elapsed += 11
      payload
    end

    expect(reconcile).to eq(0)
    expect(client).to have_received(:pull_request).once
    expect(other_target.reload.prerequisite_merge_checked_at).to be_nil
  end

  # @spec GITHUB-SYNC-022
  it "refreshes already repaired dependents when a later target hits the rate limit" do
    other_project = create(:project, account: project.account)
    FeatureFlags.enable!(:partial_closeout_lane_read_model, project: other_project)
    create(:issue_dependency, issue: create(:issue, project: other_project), depends_on_issue: target)
    later_target = create(:issue, :pull_request, project:, github_state: "closed", pr_review_phase: "draft")
    create(:issue_dependency, issue: source, depends_on_issue: later_target)
    allow(client).to receive(:rate_limit_remaining!).and_return(100, 9)

    expect do
      expect { reconcile }.to raise_error(GithubClient::RateLimitError)
    end.to have_enqueued_job(RecomputePartialCloseoutProjectionJob).with(other_project.id)
    expect(target.reload.pr_review_phase).to eq("merged")
    expect(later_target.reload.prerequisite_merge_checked_at).to be_nil
  end

  # @spec GITHUB-SYNC-022
  it "records unavailable rate-budget probes without inferring a merge" do
    allow(client).to receive(:rate_limit_remaining!).and_raise(Octokit::Unauthorized)
    expect(reconcile).to eq(0)
    expect(target.reload).to have_attributes(pr_review_phase: "draft", prerequisite_merge_checked_at: be_present)
    expect(client).not_to have_received(:pull_request)
  end
end
