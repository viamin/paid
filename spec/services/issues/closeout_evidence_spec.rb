# frozen_string_literal: true

require "rails_helper"

RSpec.describe Issues::CloseoutEvidence do # @spec PARTIAL-CLOSEOUT-001
  let(:account) { create(:account) }
  let(:actor) { create(:user, :member, account:) }
  let(:project) { create(:project, account: account, owner: "acme", repo: "alpha") }
  let(:issue) { create(:issue, project: project, github_state: "open") }

  def merged_pr(project:, number:, parent_issue_id: nil, created_at: 2.days.ago, **attrs)
    create(
      :issue,
      :pull_request,
      project: project,
      github_number: number,
      github_state: "closed",
      pr_review_phase: "merged",
      parent_issue_id: parent_issue_id,
      created_at: created_at,
      **attrs
    )
  end

  def open_pr(project:, number:, github_html_url: nil)
    create(
      :issue,
      :pull_request,
      project: project,
      github_number: number,
      github_state: "open",
      pr_review_phase: "ready",
      github_html_url: github_html_url
    )
  end

  def completed_create_pr_run(project:, issue:, number:, url:, **attrs)
    create(
      :agent_run,
      :completed,
      project: project,
      issue: issue,
      goal: "create_pr",
      pull_request_number: number,
      pull_request_url: url,
      **attrs
    )
  end

  it "reports no evidence for an untouched issue" do
    result = described_class.call(issue)

    expect(result.present?).to be(false)
    expect(result.merged_prs).to be_empty
    expect(result.no_code_required_at).to be_nil
  end

  it "collects a merged PR row linked via parent_issue_id" do
    pr = merged_pr(project: project, number: 12, parent_issue_id: issue.id,
      merged_commit_sha: "b" * 40, last_scanned_head_sha: "c" * 40)

    result = described_class.call(issue)

    expect(result.present?).to be(true)
    expect(result.merged_prs.map(&:number)).to contain_exactly(12)
    expect(result.merged_prs.first.url).to eq(pr.github_url)
    expect(result.merged_prs.first.revision).to eq("b" * 40)
    expect(result.merged_prs.first.reviewed_head_sha).to eq("c" * 40)
    expect(result.terminal_at).to be_present
  end

  # @spec PARTIAL-CLOSEOUT-074
  it "retains a missing normal delivery revision as unknown rather than using a run commit" do
    pr = merged_pr(project:, number: 13, parent_issue_id: issue.id, merged_commit_sha: nil)
    completed_create_pr_run(project:, issue:, number: pr.github_number, url: pr.github_url,
      result_commit_sha: "d" * 40)

    expect(described_class.call(issue).merged_prs.first.revision).to be_nil
  end

  # @spec PARTIAL-CLOSEOUT-063
  it "accepts a current, authorized shared merged PR without reparenting it" do
    source = create(:issue, project:, github_state: "open")
    pr = merged_pr(project:, number: 5305, parent_issue_id: source.id, github_html_url: "https://github.com/acme/alpha/pull/5305", merged_commit_sha: "a" * 40)
    association = Issues::AssociateSharedDeliveryEvidence.call(issue:, pull_request: pr, actor:)

    expect(association).to be_persisted
    expect(pr.reload.parent_issue_id).to eq(source.id)
    expect(described_class.call(issue).merged_prs.map(&:url)).to contain_exactly(pr.github_html_url)
  end

  # @spec PARTIAL-CLOSEOUT-063
  it "fails closed when a shared delivery PR revision changes" do
    pr = merged_pr(project:, number: 5305, github_html_url: "https://github.com/acme/alpha/pull/5305", merged_commit_sha: "a" * 40)
    Issues::AssociateSharedDeliveryEvidence.call(issue:, pull_request: pr, actor:)
    pr.update!(merged_commit_sha: "b" * 40)

    expect(described_class.call(issue).present?).to be(false)
  end

  # @spec PARTIAL-CLOSEOUT-063
  it "fails closed when a shared delivery PR is reopened" do
    pr = merged_pr(project:, number: 5305, github_html_url: "https://github.com/acme/alpha/pull/5305", merged_commit_sha: "a" * 40)
    Issues::AssociateSharedDeliveryEvidence.call(issue:, pull_request: pr, actor:)
    pr.update!(github_state: "open")

    expect(described_class.call(issue).present?).to be(false)
  end

  # @spec PARTIAL-CLOSEOUT-063
  it "refuses to associate a reopened PR with a historical merged phase" do
    pr = merged_pr(project:, number: 5305, github_html_url: "https://github.com/acme/alpha/pull/5305", merged_commit_sha: "a" * 40)
    pr.update!(github_state: "open")

    expect {
      Issues::AssociateSharedDeliveryEvidence.call(issue:, pull_request: pr, actor:)
    }.to raise_error(ActiveRecord::RecordInvalid, /must be a merged pull request/)
  end

  # @spec PARTIAL-CLOSEOUT-063
  it "rejects a stored PR URL outside the pull request repository" do
    pr = merged_pr(project:, number: 5305,
      github_html_url: "https://github.com/other/repository/pull/5305", merged_commit_sha: "a" * 40)

    expect {
      Issues::AssociateSharedDeliveryEvidence.call(issue:, pull_request: pr, actor:)
    }.to raise_error(ActiveRecord::RecordInvalid, /canonical GitHub URL/)
  end

  # @spec PARTIAL-CLOSEOUT-063
  it "rejects an actor without project issue-management permission" do
    viewer = create(:user, :viewer, account:)
    pr = merged_pr(project:, number: 5305,
      github_html_url: "https://github.com/acme/alpha/pull/5305", merged_commit_sha: "a" * 40)

    expect {
      Issues::AssociateSharedDeliveryEvidence.call(issue:, pull_request: pr, actor: viewer)
    }.to raise_error(Pundit::NotAuthorizedError)
    expect(SharedDeliveryEvidenceAssociation.where(issue:)).to be_empty
  end

  it "collects a merged PR matched via the originating run's pull_request_number" do
    merged_pr(project: project, number: 55)
    completed_create_pr_run(project: project, issue: issue, number: 55,
      url: "https://github.com/acme/alpha/pull/55")

    result = described_class.call(issue)

    expect(result.merged_prs.map(&:number)).to contain_exactly(55)
    expect(result.merged_prs.first.run_id).to be_present
  end

  it "ignores open or closed-unmerged PR rows" do
    create(:issue, :pull_request, project: project, github_number: 7, github_state: "open",
      pr_review_phase: "ready", parent_issue_id: issue.id)
    create(:issue, :pull_request, project: project, github_number: 8, github_state: "closed",
      pr_review_phase: "draft", parent_issue_id: issue.id)

    expect(described_class.call(issue).present?).to be(false)
  end

  it "ignores an upstream-synced merged PR that collides in number with the run's unmerged fork PR" do
    # GitHub PR numbers are per-repo, so a fork PR and an upstream-synced PR
    # can share a github_number in the same project. The run's persisted
    # pull_request_url must match the merged PR it is supposed to be evidence
    # for; the upstream PR's merge cannot mark the run's open fork PR as
    # terminal closeout evidence (#4130 review).
    merged_pr(project: project, number: 99,
      source: Issue::UPSTREAM_PULL_REQUEST_SOURCE,
      github_html_url: "https://github.com/upstream/repo/pull/99")
    completed_create_pr_run(project: project, issue: issue, number: 99,
      url: "https://github.com/acme/alpha/pull/99")

    expect(described_class.call(issue).present?).to be(false)
  end

  it "matches via the null-URL fallback when github_html_url is not yet synced" do
    # Same repo-qualified URL fallback as
    # Issue.paid_generated_pull_request_source_issue_ids: a PR row whose
    # github_html_url has not been hydrated yet still correlates to a run
    # whose pull_request_url equals the project owner/repo URL constructed
    # from the project row (#4130 review).
    merged_pr(project: project, number: 77)
    completed_create_pr_run(project: project, issue: issue, number: 77,
      url: "https://github.com/acme/alpha/pull/77")

    result = described_class.call(issue)

    expect(result.merged_prs.map(&:number)).to contain_exactly(77)
  end

  # @spec PARTIAL-CLOSEOUT-047
  it "normalizes blank URLs before merging parent and run-linked PR evidence" do
    pr = merged_pr(project:, number: 78, parent_issue_id: issue.id, github_html_url: "", created_at: 2.days.ago)
    run = completed_create_pr_run(project:, issue:, number: 78, url: "", completed_at: 1.hour.ago)

    result = described_class.call(issue)
    direct_result = described_class.merged_pull_requests(issue)

    expect(result.merged_prs.map(&:url)).to contain_exactly("#{project.github_url}/pull/78")
    expect(result.merged_prs.first.run_id).to eq(run.id)
    expect(result.terminal_at).to eq(run.completed_at)
    expect(direct_result.map(&:url)).to contain_exactly("#{project.github_url}/pull/78")
    expect(direct_result.first.terminal_at).to eq(run.completed_at)
    expect(direct_result.first.terminal_at).not_to eq(pr.created_at)
  end

  it "does not fabricate terminal evidence from an unrelated upstream PR when the run's fork PR is open" do
    # The exact hazard called out in #4130's review: a run on the project's
    # fork produces PR #42, but PR #42 is also an upstream-synced PR that
    # is merged. Without URL correlation the number-only join treats the
    # upstream merge as terminal evidence for the source issue and
    # ResolveCloseout would mark the open issue closed via MCP.
    open_pr(project: project, number: 42,
      github_html_url: "https://github.com/acme/alpha/pull/42")
    merged_pr(project: project, number: 42,
      source: Issue::UPSTREAM_PULL_REQUEST_SOURCE,
      github_html_url: "https://github.com/upstream/repo/pull/42")
    completed_create_pr_run(project: project, issue: issue, number: 42,
      url: "https://github.com/acme/alpha/pull/42")

    expect(described_class.call(issue).present?).to be(false)
  end

  it "uses the run's recorded PR URL — not the fork project URL — for pr_target: 'upstream' evidence" do
    # When pr_target is 'upstream' the create_pr run produces a PR in
    # upstream_full_name, but project.github_url still points at the fork.
    # Reconstructing #{project.github_url}/pull/<n> for the Inbox evidence
    # link sends the operator to a fork PR with the same number that may be
    # unrelated or open (#4130 review). The correlated run's URL is the
    # actual upstream PR URL and must be preserved.
    upstream_project = create(:project, :upstream_pr_target, account: account, owner: "acme", repo: "alpha")
    upstream_issue = create(:issue, project: upstream_project, github_state: "open")
    upstream_pr_url = "https://github.com/upstream-owner/upstream-repo/pull/314"
    merged_pr(project: upstream_project, number: 314, github_html_url: upstream_pr_url)
    completed_create_pr_run(project: upstream_project, issue: upstream_issue, number: 314, url: upstream_pr_url)

    result = described_class.call(upstream_issue)

    expect(result.merged_prs.map(&:url)).to contain_exactly(upstream_pr_url)
  end

  # @spec PARTIAL-CLOSEOUT-047
  it "keeps same-number merged PRs in different repositories distinct" do
    fork_url = "https://github.com/acme/alpha/pull/42"
    upstream_url = "https://github.com/upstream/repo/pull/42"
    merged_pr(project:, number: 42, parent_issue_id: issue.id, github_html_url: fork_url, body: "Fork evidence")
    merged_pr(project:, number: 42, parent_issue_id: issue.id, github_html_url: upstream_url,
      source: Issue::UPSTREAM_PULL_REQUEST_SOURCE, body: "Upstream evidence")
    run = completed_create_pr_run(project:, issue:, number: 42, url: fork_url)

    result = described_class.call(issue)

    expect(result.merged_prs.map(&:url)).to contain_exactly(fork_url, upstream_url)
    expect(result.merged_prs.find { |pr| pr.url == fork_url }.run_id).to eq(run.id)
    expect(result.merged_prs.find { |pr| pr.url == upstream_url }.run_id).to be_nil
    expect(described_class.merged_pull_requests(issue).map(&:url)).to contain_exactly(fork_url, upstream_url)
  end

  # @spec PARTIAL-CLOSEOUT-001
  it "preserves the existing outcome digest for a unique PR number" do
    pr = merged_pr(project:, number: 12, parent_issue_id: issue.id)

    result = described_class.call(issue)
    canonical = "merged:12@#{pr.created_at.utc.iso8601};;no_code:"

    expect(result.digest).to eq(Digest::SHA256.hexdigest(canonical))
  end

  it "includes a no-code-required declaration as terminal-run evidence" do
    issue.update!(no_code_required_at: 3.hours.ago)

    result = described_class.call(issue.reload)

    expect(result.present?).to be(true)
    expect(result.no_code_required_at).to be_present
  end

  it "produces a different digest when new terminal evidence arrives" do
    merged_pr(project: project, number: 12, parent_issue_id: issue.id)
    before = described_class.call(issue)

    merged_pr(project: project, number: 13, parent_issue_id: issue.id)
    after = described_class.call(issue)

    expect(after.digest).not_to eq(before.digest)
    expect(after.terminal_at).to be >= before.terminal_at
  end

  it "keeps the digest stable when nothing changed" do
    merged_pr(project: project, number: 12, parent_issue_id: issue.id)

    expect(described_class.call(issue).digest).to eq(described_class.call(issue.reload).digest)
  end

  # @spec PARTIAL-CLOSEOUT-047
  it "tracks changed PR descriptions without changing the terminal outcome generation" do
    pr = merged_pr(project:, number: 12, parent_issue_id: issue.id, body: "Initial evidence")
    before = described_class.call(issue)

    pr.update!(body: "Corrected evidence")
    after = described_class.call(issue)

    expect(after.digest).to eq(before.digest)
    expect(after.pr_body_revision).not_to eq(before.pr_body_revision)
  end

  # @spec PARTIAL-CLOSEOUT-063
  it "tracks a replacement association pinned to a new merge revision" do
    pr = merged_pr(project:, number: 5305,
      github_html_url: "https://github.com/acme/alpha/pull/5305", merged_commit_sha: "a" * 40,
      body: "Shared implementation")
    association = Issues::AssociateSharedDeliveryEvidence.call(issue:, pull_request: pr, actor:)
    before = described_class.call(issue)

    association.update!(revoked_at: Time.current)
    pr.update!(merged_commit_sha: "b" * 40)
    Issues::AssociateSharedDeliveryEvidence.call(issue:, pull_request: pr, actor:)
    after = described_class.call(issue)

    expect(after.digest).not_to eq(before.digest)
    expect(after.pr_body_revision).not_to eq(before.pr_body_revision)
  end
end
