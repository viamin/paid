# frozen_string_literal: true

require "rails_helper"

RSpec.describe Issues::ReconcilePullRequestSource do
  let(:project) { create(:project) }

  it "links a synced PR to the one source issue recorded by its completed run" do # @spec EAGER-QUEUE-009
    source = create(:issue, project: project)
    pull_request = create(:issue, :pull_request, project: project, github_number: 42, parent_issue_id: nil)
    create(:agent_run, :completed, project: project, issue: source, goal: "create_pr",
      pull_request_number: 42, pull_request_url: pull_request.github_url)

    described_class.call(pull_request: pull_request)

    expect(pull_request.reload.parent_issue).to eq(source)
  end

  it "links a PR to the source recorded by a run that failed after publishing it" do # @spec EAGER-QUEUE-009
    # Review follow-up on #4039: reserve_pull_request! persists the PR
    # number before complete! runs, so a completion-gate failure marks the
    # run failed while its PR is already open on GitHub. The recorded
    # number is the source evidence, not the terminal status.
    source = create(:issue, project: project)
    pull_request = create(:issue, :pull_request, project: project, github_number: 42, parent_issue_id: nil)
    create(:agent_run, :failed, project: project, issue: source, goal: "create_pr",
      pull_request_number: 42, pull_request_url: pull_request.github_url)

    described_class.call(pull_request: pull_request)

    expect(pull_request.reload.parent_issue).to eq(source)
  end

  it "does not guess when runs for the same PR disagree about the source" do # @spec EAGER-QUEUE-010
    first_source = create(:issue, project: project)
    second_source = create(:issue, project: project)
    pull_request = create(:issue, :pull_request, project: project, github_number: 42, parent_issue_id: nil)
    create(:agent_run, :completed, project: project, issue: first_source, goal: "create_pr",
      pull_request_number: 42, pull_request_url: pull_request.github_url)
    create(:agent_run, :completed, project: project, issue: second_source, goal: "create_pr",
      pull_request_number: 42, pull_request_url: pull_request.github_url)

    expect(Rails.logger).to receive(:warn).with(hash_including(message: "github_sync.pull_request_source_conflict"))

    described_class.call(pull_request: pull_request)

    expect(pull_request.reload.parent_issue_id).to be_nil
  end

  it "deduplicates producing-run and closing-reference evidence for the same issue" do # @spec EAGER-QUEUE-009 PRIORITY-LABEL-SYNC-006
    source = create(:issue, project: project, github_number: 12)
    pull_request = create(:issue, :pull_request, project: project, github_number: 42,
      parent_issue_id: nil, body: "Closes #12")
    create(:agent_run, :completed, project: project, issue: source, goal: "create_pr",
      pull_request_number: 42, pull_request_url: pull_request.github_url)

    described_class.call(pull_request: pull_request)

    expect(pull_request.reload.parent_issue).to eq(source)
    expect(described_class.candidate_source_issues(pull_request)).to contain_exactly(source)
    expect(pull_request.implementation_links.find_by!(issue: source).evidence).to eq("agent_run")
  end

  it "preserves a PR follow-up run's original source issue" do # @spec EAGER-QUEUE-010
    source = create(:issue, project: project)
    follow_up_pr = create(:issue, :pull_request, project: project, github_number: 41, parent_issue: source)
    pull_request = create(:issue, :pull_request, project: project, github_number: 42, parent_issue_id: nil)
    create(:agent_run, :completed, project: project, issue: follow_up_pr, goal: "create_pr",
      pull_request_number: 42, pull_request_url: pull_request.github_url)

    described_class.call(pull_request: pull_request)

    expect(pull_request.reload.parent_issue).to eq(source)
  end

  it "does not attribute a run to an upstream-synced PR that collides in number with a fork PR" do
    # GitHub PR numbers are per-repo, so a fork-side Issue row and an
    # upstream-synced Issue row (source: upstream_pull_request) can share the
    # same github_number in the same project. Matching on number alone would
    # wrongly treat the run that produced the fork PR as evidence for the
    # unrelated upstream PR.
    source = create(:issue, project: project)
    fork_pull_request = create(:issue, :pull_request, project: project, github_number: 42)
    upstream_pull_request = create(:issue, :pull_request, project: project, github_number: 42,
      source: Issue::UPSTREAM_PULL_REQUEST_SOURCE, parent_issue_id: nil,
      github_html_url: "https://github.com/upstream/repo/pull/42")
    create(:agent_run, :completed, project: project, issue: source, goal: "create_pr",
      pull_request_number: 42, pull_request_url: fork_pull_request.github_url)

    described_class.call(pull_request: upstream_pull_request)

    expect(upstream_pull_request.reload.parent_issue_id).to be_nil
  end

  it "links a manually opened PR from a closing reference" do # @spec EAGER-QUEUE-010 PRIORITY-LABEL-SYNC-006
    source = create(:issue, project: project, github_number: 12)
    pull_request = create(:issue, :pull_request, project: project, body: "Closes #12")

    described_class.call(pull_request: pull_request)

    expect(pull_request.reload.implementation_issues).to contain_exactly(source)
    expect(pull_request.parent_issue).to eq(source)
  end

  it "removes legacy parent provenance and inherited priority when its closing reference disappears" do # @spec PRIORITY-LABEL-SYNC-006
    create(:issue, project: project, github_number: 12, labels: [ "P1" ])
    pull_request = create(:issue, :pull_request, project: project, body: "Closes #12", labels: [ "P1" ])
    client = instance_double(GithubClient)
    allow(client).to receive(:remove_labels_from_issue).and_return(removed: [ "P1" ], failed: [])
    allow(project).to receive(:client).and_return(client)
    described_class.call(pull_request: pull_request)
    pull_request.update!(body: "No implementation reference")

    described_class.call(pull_request: pull_request)

    expect(pull_request.reload.parent_issue).to be_nil
    expect(pull_request.implementation_issues).to be_empty
    expect(pull_request.labels).not_to include("P1")
  end

  it "does not clear producing-run parent provenance when a closing reference disappears" do # @spec EAGER-QUEUE-009 PRIORITY-LABEL-SYNC-006
    source = create(:issue, project: project, github_number: 12)
    pull_request = create(:issue, :pull_request, project: project, github_number: 42,
      parent_issue: source, body: "Closes #12")
    create(:agent_run, :completed, project: project, issue: source, goal: "create_pr",
      pull_request_number: 42, pull_request_url: pull_request.github_url)
    described_class.call(pull_request: pull_request)
    pull_request.update!(body: "No implementation reference")

    described_class.call(pull_request: pull_request)

    expect(pull_request.reload.parent_issue).to eq(source)
    expect(pull_request.implementation_links.find_by!(issue: source).evidence).to eq("agent_run")
  end

  it "preserves Development links when GitHub evidence is unavailable and removes them when empty" do # @spec PRIORITY-LABEL-SYNC-006
    source = create(:issue, project: project, github_number: 12)
    pull_request = create(:issue, :pull_request, project: project)
    create(:pull_request_implementation_link, pull_request:, issue: source, evidence: "github_development")

    described_class.call(pull_request:, development_issue_references: nil)
    expect(pull_request.reload.implementation_issues).to contain_exactly(source)

    described_class.call(pull_request:, development_issue_references: [])
    expect(pull_request.reload.implementation_issues).to be_empty
  end

  it "matches Development links by repository and issue number" do # @spec PRIORITY-LABEL-SYNC-006
    source = create(:issue, project: project, github_number: 12)
    wrong_repository = { repository: "other/repo", number: 12 }
    matching = { repository: project.issue_target_repository, number: 12 }
    pull_request = create(:issue, :pull_request, project: project)

    described_class.call(pull_request:, development_issue_references: [ wrong_repository, matching ])

    expect(pull_request.reload.implementation_issues).to contain_exactly(source)
    expect(pull_request.implementation_links.find_by!(issue: source).evidence).to eq("github_development")
  end

  it "records every closing-reference implementation issue without treating dependencies as sources" do # @spec PRIORITY-LABEL-SYNC-006
    first = create(:issue, project: project, github_number: 12)
    second = create(:issue, project: project, github_number: 14)
    create(:issue, project: project, github_number: 13)
    pull_request = create(:issue, :pull_request, project: project,
      body: "Resolves #12 and #14. Depends on #13. See #13.")

    described_class.call(pull_request: pull_request)

    expect(pull_request.reload.implementation_issues).to contain_exactly(first, second)
    expect(pull_request.parent_issue).to be_nil
  end

  it "previews the producing-run source ahead of conflicting explicit evidence" do # @spec EAGER-QUEUE-012
    run_source = create(:issue, project:, github_number: 12)
    create(:issue, project:, github_number: 14)
    pull_request = create(:issue, :pull_request, project:, github_number: 42, body: "Closes #14")
    create(:agent_run, :completed, project:, issue: run_source, goal: "create_pr",
      pull_request_number: 42, pull_request_url: pull_request.github_url)

    expect(described_class.candidate_source_issues(pull_request)).to eq([ run_source ])
  end

  it "retries a failed priority removal by pull request after deleting the final link" do # @spec PRIORITY-LABEL-SYNC-005 PRIORITY-LABEL-SYNC-006
    source = create(:issue, project:, github_number: 12, labels: [ "P1" ])
    pull_request = create(:issue, :pull_request, project:, body: "Closes #12", labels: [ "P1" ],
      inherited_priority_label: "P1")
    client = instance_double(GithubClient)
    allow(client).to receive(:remove_labels_from_issue)
      .and_raise(GithubClient::ApiError.new("unavailable", status: 503))
    allow(project).to receive(:client).and_return(client)
    described_class.call(pull_request:)
    pull_request.update!(body: "No implementation reference")

    expect { described_class.call(pull_request:) }
      .to have_enqueued_job(Issues::SyncPriorityLabelsToPullRequestJob)
      .with(pull_request_id: pull_request.id)
    expect(pull_request.reload.implementation_issues).not_to include(source)
  end
end
