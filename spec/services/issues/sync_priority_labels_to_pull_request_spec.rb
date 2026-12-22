# frozen_string_literal: true

require "rails_helper"

RSpec.describe Issues::SyncPriorityLabelsToPullRequest do
  describe ".call" do
    let(:project) { create(:project, owner: "viamin", repo: "paid") }
    let(:github_client) { instance_double(GithubClient) }

    before do
      allow(GithubClient).to receive(:new).and_return(github_client)
      allow(github_client).to receive(:add_labels_to_issue)
      allow(github_client).to receive(:remove_labels_from_issue).and_return(removed: [], failed: [])
    end

    def create_linked_pull_request(issue, pr_labels:, github_number: 416)
      create(:agent_run, :completed,
        project: project,
        issue: issue,
        goal: "create_pr",
        pull_request_number: github_number,
        pull_request_url: "https://github.com/viamin/paid/pull/#{github_number}")
      create(:issue, :pull_request,
        project: project,
        github_number: github_number,
        labels: pr_labels)
    end

    # @spec PRIORITY-LABEL-SYNC-001
    it "adds a newly set priority label and removes the stale one" do
      issue = create(:issue, project: project, labels: [ "P1", "bug" ])
      pull_request = create_linked_pull_request(issue, pr_labels: [ "P2", "paid-generated" ])
      allow(github_client).to receive(:remove_labels_from_issue).and_return(removed: [ "P2" ], failed: [])

      described_class.call(issue: issue, project: project)

      expect(github_client).to have_received(:add_labels_to_issue).with("viamin/paid", 416, [ "P1" ])
      expect(github_client).to have_received(:remove_labels_from_issue).with("viamin/paid", 416, [ "P2" ])
      expect(pull_request.reload.labels).to contain_exactly("paid-generated", "P1")
    end

    # @spec PRIORITY-LABEL-SYNC-001
    it "removes the priority label entirely when the issue's priority is cleared" do
      issue = create(:issue, project: project, labels: [ "bug" ])
      pull_request = create_linked_pull_request(issue, pr_labels: [ "P2", "paid-generated" ])
      allow(github_client).to receive(:remove_labels_from_issue).and_return(removed: [ "P2" ], failed: [])

      described_class.call(issue: issue, project: project)

      expect(github_client).not_to have_received(:add_labels_to_issue)
      expect(github_client).to have_received(:remove_labels_from_issue).with("viamin/paid", 416, [ "P2" ])
      expect(pull_request.reload.labels).to contain_exactly("paid-generated")
    end

    # @spec PRIORITY-LABEL-SYNC-003
    it "never touches non-priority labels" do
      issue = create(:issue, project: project, labels: [ "P1", "bug", "needs-design" ])
      pull_request = create_linked_pull_request(issue, pr_labels: [ "paid-generated", "paid-automation" ])

      described_class.call(issue: issue, project: project)

      expect(github_client).to have_received(:add_labels_to_issue).with("viamin/paid", 416, [ "P1" ])
      expect(github_client).not_to have_received(:remove_labels_from_issue)
      expect(pull_request.reload.labels).to contain_exactly("paid-generated", "paid-automation", "P1")
    end

    it "is a no-op when the priority labels already match" do
      issue = create(:issue, project: project, labels: [ "P1" ])
      create_linked_pull_request(issue, pr_labels: [ "P1", "paid-generated" ])

      described_class.call(issue: issue, project: project)

      expect(github_client).not_to have_received(:add_labels_to_issue)
      expect(github_client).not_to have_received(:remove_labels_from_issue)
    end

    it "mirrors a manual implementation link when it is established after triage" do # @spec PRIORITY-LABEL-SYNC-001 PRIORITY-LABEL-SYNC-006
      issue = create(:issue, project: project, labels: [ "P1" ])
      pull_request = create(:issue, :pull_request, project: project, labels: [ "P2", "manual" ],
        inherited_priority_label: "P2")
      create(:pull_request_implementation_link, pull_request: pull_request, issue: issue)
      allow(github_client).to receive(:remove_labels_from_issue).and_return(removed: [ "P2" ], failed: [])

      described_class.call_for_pull_request(pull_request:)

      expect(github_client).to have_received(:add_labels_to_issue).with("viamin/paid", pull_request.github_number, [ "P1" ])
      expect(pull_request.reload.labels).to contain_exactly("P1", "manual")
    end

    it "uses the highest priority across a PR's implementation issues" do # @spec PRIORITY-LABEL-SYNC-001 PRIORITY-LABEL-SYNC-006
      p2 = create(:issue, project: project, labels: [ "P2" ])
      p1 = create(:issue, project: project, labels: [ "P1" ])
      pull_request = create(:issue, :pull_request, project: project, labels: [ "manual" ])
      create(:pull_request_implementation_link, pull_request: pull_request, issue: p2)
      create(:pull_request_implementation_link, pull_request: pull_request, issue: p1)

      described_class.call_for_pull_request(pull_request:)

      expect(github_client).to have_received(:add_labels_to_issue).with("viamin/paid", pull_request.github_number, [ "P1" ])
    end

    it "inherits priority from an issue that auto-pick skips" do # @spec PRIORITY-LABEL-SYNC-006
      issue = create(:issue, project:, labels: [ "P1", "tracking" ])
      pull_request = create(:issue, :pull_request, project:, labels: [ "manual" ])
      create(:pull_request_implementation_link, pull_request:, issue:)

      described_class.call_for_pull_request(pull_request:)

      expect(github_client).to have_received(:add_labels_to_issue).with("viamin/paid", pull_request.github_number, [ "P1" ])
    end

    it "preserves an explicit PR priority that differs from Paid's last inherited value" do # @spec PRIORITY-LABEL-SYNC-006
      issue = create(:issue, project:, labels: [ "P1" ])
      pull_request = create(:issue, :pull_request, project:, labels: [ "P2", "manual" ],
        inherited_priority_label: "P1")
      create(:pull_request_implementation_link, pull_request:, issue:)

      described_class.call_for_pull_request(pull_request:)

      expect(github_client).not_to have_received(:add_labels_to_issue)
      expect(github_client).not_to have_received(:remove_labels_from_issue)
      expect(pull_request.reload.labels).to contain_exactly("P2", "manual")
    end

    it "records the priority Paid inherits for later override detection" do # @spec PRIORITY-LABEL-SYNC-006
      issue = create(:issue, project:, labels: [ "P1" ])
      pull_request = create(:issue, :pull_request, project:, labels: [ "manual" ])
      create(:pull_request_implementation_link, pull_request:, issue:)

      described_class.call_for_pull_request(pull_request:)

      expect(pull_request.reload.inherited_priority_label).to eq("P1")
    end

    # @spec PRIORITY-LABEL-SYNC-002
    it "does not sync when inherit_priority_labels is disabled" do
      project.update!(inherit_priority_labels: false)
      issue = create(:issue, project: project, labels: [ "P1" ])
      create_linked_pull_request(issue, pr_labels: [ "P2" ])

      described_class.call(issue: issue, project: project)

      expect(github_client).not_to have_received(:add_labels_to_issue)
      expect(github_client).not_to have_received(:remove_labels_from_issue)
    end

    # @spec PRIORITY-LABEL-SYNC-002
    it "does not sync when the project targets PRs upstream" do
      project.update!(
        pr_target: "upstream", upstream_full_name: "upstream/repo",
        auto_add_labels_enabled: false, inherit_priority_labels: false, auto_fix_merge_conflicts: false
      )
      issue = create(:issue, project: project, labels: [ "P1" ])
      create(:agent_run, :completed,
        project: project,
        issue: issue,
        goal: "create_pr",
        pull_request_number: 416,
        pull_request_url: "https://github.com/upstream/repo/pull/416")
      create(:issue, :pull_request,
        project: project,
        github_number: 416,
        github_html_url: "https://github.com/upstream/repo/pull/416",
        source: Issue::UPSTREAM_PULL_REQUEST_SOURCE,
        labels: [ "P2" ])

      described_class.call(issue: issue, project: project)

      expect(github_client).not_to have_received(:add_labels_to_issue)
      expect(github_client).not_to have_received(:remove_labels_from_issue)
    end

    # @spec PRIORITY-LABEL-SYNC-002
    it "is a no-op when the issue has no open Paid-created pull request" do
      issue = create(:issue, project: project, labels: [ "P1" ])

      expect { described_class.call(issue: issue, project: project) }.not_to raise_error
      expect(github_client).not_to have_received(:add_labels_to_issue)
    end

    it "does not sync against a pull request the issue itself is" do
      pull_request = create(:issue, :pull_request, project: project, labels: [ "P1" ])

      described_class.call(issue: pull_request, project: project)

      expect(github_client).not_to have_received(:add_labels_to_issue)
    end

    # @spec PRIORITY-LABEL-SYNC-004
    it "logs and swallows a GithubClient error instead of raising" do
      issue = create(:issue, project: project, labels: [ "P1" ])
      pull_request = create_linked_pull_request(issue, pr_labels: [ "P2" ])
      allow(github_client).to receive(:add_labels_to_issue).and_raise(GithubClient::ApiError.new("boom", status: 500))
      allow(Rails.logger).to receive(:warn)

      expect { described_class.call(issue: issue, project: project) }.not_to raise_error

      expect(Rails.logger).to have_received(:warn).with(hash_including(
        message: "github_sync.priority_labels_reconcile_failed",
        project_id: project.id,
        pull_request_id: pull_request.id
      ))
      expect(pull_request.reload.labels).to eq([ "P2" ])
    end

    # @spec PRIORITY-LABEL-SYNC-005
    it "enqueues a bounded retry job when the GitHub write fails" do
      issue = create(:issue, project: project, labels: [ "P1" ])
      create_linked_pull_request(issue, pr_labels: [ "P2" ])
      allow(github_client).to receive(:add_labels_to_issue).and_raise(GithubClient::ApiError.new("boom", status: 500))

      expect { described_class.call(issue: issue, project: project) }
        .to have_enqueued_job(Issues::SyncPriorityLabelsToPullRequestJob).with(issue_id: issue.id)
    end

    # @spec PRIORITY-LABEL-SYNC-005
    it "enqueues a retry when removing a stale priority label reports a failure" do
      issue = create(:issue, project: project, labels: [ "bug" ])
      pull_request = create_linked_pull_request(issue, pr_labels: [ "P1", "P2", "paid-generated" ])
      allow(github_client).to receive(:remove_labels_from_issue).and_return(
        removed: [ "P1" ], failed: [ { label: "P2", error: "temporary failure" } ]
      )

      expect { described_class.call(issue: issue, project: project) }
        .to have_enqueued_job(Issues::SyncPriorityLabelsToPullRequestJob).with(issue_id: issue.id)

      expect(pull_request.reload.labels).to contain_exactly("P2", "paid-generated")
      expect(pull_request.inherited_priority_label).to be_nil
    end

    # A partially applied replacement keeps the inherited label next to the
    # desired one. That is a pending removal, not a human override, so the
    # queued retry still removes the stale label.
    # @spec PRIORITY-LABEL-SYNC-005
    it "removes the stale inherited label when the queued retry repairs a partial replacement" do
      issue = create(:issue, project: project, labels: [ "P1" ])
      pull_request = create(:issue, :pull_request, project: project, labels: [ "P2" ],
        inherited_priority_label: "P2")
      create(:pull_request_implementation_link, pull_request: pull_request, issue: issue)
      allow(github_client).to receive(:remove_labels_from_issue).and_return(
        { removed: [], failed: [ { label: "P2", error: "temporary failure" } ] },
        { removed: [ "P2" ], failed: [] }
      )

      expect { described_class.call_for_pull_request(pull_request:) }
        .to have_enqueued_job(Issues::SyncPriorityLabelsToPullRequestJob).with(pull_request_id: pull_request.id)
      expect(pull_request.reload.labels).to contain_exactly("P1", "P2")

      Issues::SyncPriorityLabelsToPullRequestJob.perform_now(pull_request_id: pull_request.id)

      expect(github_client).to have_received(:remove_labels_from_issue)
        .with("viamin/paid", pull_request.github_number, [ "P2" ]).twice
      expect(pull_request.reload.labels).to contain_exactly("P1")
      expect(pull_request.inherited_priority_label).to eq("P1")
    end

    # @spec PRIORITY-LABEL-SYNC-005
    it "does not enqueue a retry when reconciliation succeeds" do
      issue = create(:issue, project: project, labels: [ "P1" ])
      create_linked_pull_request(issue, pr_labels: [ "P2" ])

      expect { described_class.call(issue: issue, project: project) }
        .not_to have_enqueued_job(Issues::SyncPriorityLabelsToPullRequestJob)
    end

    # @spec PRIORITY-LABEL-SYNC-005
    it "re-raises the GithubClient error from call! without enqueueing a retry" do
      issue = create(:issue, project: project, labels: [ "P1" ])
      create_linked_pull_request(issue, pr_labels: [ "P2" ])
      allow(github_client).to receive(:add_labels_to_issue).and_raise(GithubClient::ApiError.new("boom", status: 500))

      expect { described_class.call!(issue: issue) }.to raise_error(GithubClient::ApiError)
      expect(Issues::SyncPriorityLabelsToPullRequestJob).not_to have_been_enqueued
    end

    # @spec LABEL-INTEGRATION-004
    it "neither sends nor persists label changes when writes are suppressed" do
      project.update!(label_integration_mode: "read_only")
      issue = create(:issue, project: project, labels: [ "P1" ])
      pull_request = create_linked_pull_request(issue, pr_labels: [ "P2", "paid-generated" ])
      allow(Rails.logger).to receive(:info)

      described_class.call(issue: issue, project: project)

      expect(github_client).not_to have_received(:add_labels_to_issue)
      expect(github_client).not_to have_received(:remove_labels_from_issue)
      expect(pull_request.reload.labels).to contain_exactly("P2", "paid-generated")
      expect(Issues::SyncPriorityLabelsToPullRequestJob).not_to have_been_enqueued
      expect(Rails.logger).to have_received(:info).with(hash_including(
        message: "github_sync.priority_labels_reconcile_suppressed",
        project_id: project.id,
        pull_request_id: pull_request.id
      ))
    end
  end
end
