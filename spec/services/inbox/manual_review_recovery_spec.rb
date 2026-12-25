# frozen_string_literal: true

require "rails_helper"

RSpec.describe Inbox::ManualReviewRecovery do
  let(:project) { create(:project) }

  # @spec OPERATOR-INBOX-002L
  it "classifies the dedicated reopen-review provenance before other recovery paths" do
    issue = create(:issue, project:, paid_state: "manual_review",
      manual_review_reason: Issue::REOPEN_REVIEW_REQUIRED_REASON)

    expect(described_class.call(issue:).kind).to eq(:reopen_review)
  end

  # @spec OPERATOR-INBOX-002L
  it "classifies a real unresolved dependency without parsing its reason" do
    dependency = create(:issue, project:, github_state: "open")
    issue = create(:issue, project:, paid_state: "manual_review", manual_review_reason: "unrelated text")
    issue.issue_dependencies.create!(depends_on_issue: dependency)

    recovery = described_class.call(issue:)

    expect(recovery.kind).to eq(:dependency)
    expect(recovery.dependency).to eq(dependency)
  end

  # @spec OPERATOR-INBOX-002L
  it "returns the target issue for a deployment-pending local dependency" do
    dependency = create(:issue, project:, is_pull_request: true, github_state: "closed", deployed_at: nil)
    issue = create(:issue, project:, paid_state: "manual_review", manual_review_reason: "deployment pending")
    issue.issue_dependencies.create!(depends_on_issue: dependency, requires_deployment: true)

    recovery = described_class.call(issue:)

    expect(recovery.kind).to eq(:dependency)
    expect(recovery.dependency).to eq(dependency)
  end

  # @spec OPERATOR-INBOX-002L
  it "classifies a scanner recurrence from its remediation attempt" do
    issue = create(:issue, project:, source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE,
      paid_state: "manual_review")
    create(:code_scanning_remediation_attempt, issue:, status: "verification_blocked")

    expect(described_class.call(issue:).kind).to eq(:scanner)
  end

  # @spec OPERATOR-INBOX-002L
  it "offers new-remediation authorization only for a scanner-confirmed recurrence, not a still-pending attempt" do
    confirmed_issue = create(:issue, project:, source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE,
      paid_state: "manual_review")
    create(:code_scanning_remediation_attempt, issue: confirmed_issue, status: "verification_failed")

    pending_issue = create(:issue, project:, source: Issue::SYNTHETIC_CODE_SCANNING_SOURCE,
      paid_state: "manual_review")
    create(:code_scanning_remediation_attempt, issue: pending_issue, status: "verification_blocked")

    expect(described_class.call(issue: confirmed_issue).authorize_new_remediation?).to be(true)
    expect(described_class.call(issue: pending_issue).authorize_new_remediation?).to be(false)
  end

  # @spec OPERATOR-INBOX-002M
  it "classifies a stalled draft PR's create_pr recovery from a terminal failure" do
    issue = create(:issue, project:, paid_state: "manual_review")
    pull_request = create(:issue, :pull_request, project:, github_number: 61,
      pr_review_phase: "draft")
    run = create(:agent_run, :timeout, project:, issue:, goal: "create_pr",
      pull_request_number: pull_request.github_number)

    recovery = described_class.call(issue:)

    expect(recovery).to have_attributes(kind: :create_pr, pull_request:, agent_run: run)
  end

  # @spec OPERATOR-INBOX-002M
  it "classifies create_pr recovery when an owner restarted the draft PR" do
    issue = create(:issue, project:, paid_state: "manual_review")
    pull_request = create(:issue, :pull_request, project:, github_number: 62,
      pr_review_phase: "restarted")
    run = create(:agent_run, :timeout, project:, issue:, goal: "create_pr",
      pull_request_number: pull_request.github_number)

    recovery = described_class.call(issue:)

    expect(recovery).to have_attributes(kind: :create_pr, pull_request:, agent_run: run)
  end

  # @spec OPERATOR-INBOX-002M
  it "projects a queued replacement as the active create_pr recovery" do
    issue = create(:issue, project:, paid_state: "manual_review")
    pull_request = create(:issue, :pull_request, project:, github_number: 63,
      pr_review_phase: "draft")
    failed_run = create(:agent_run, :timeout, project:, issue:, goal: "create_pr",
      pull_request_number: pull_request.github_number)
    replacement_run = create(:agent_run, :queued, project:, issue:, goal: "create_pr")
    failed_run.update!(status: "retried")

    expect(described_class.call(issue:)).to have_attributes(
      kind: :create_pr, pull_request:, agent_run: failed_run, active_run: replacement_run
    )
  end

  # @spec OPERATOR-INBOX-002L
  it "keeps an unprovenanced manual-review hold visibly unknown" do
    issue = create(:issue, project:, paid_state: "manual_review", manual_review_reason: "operator note")

    expect(described_class.call(issue:).kind).to eq(:unknown)
  end

  # @spec OPERATOR-INBOX-002L
  it "does not treat stale clarifying questions as provenance for a newer hold" do
    issue = create(:issue, project:, paid_state: "manual_review", manual_review_reason: "scanner evidence is incomplete",
      needs_input_questions: [ "What should this enhancement do?" ])

    expect(described_class.call(issue:).kind).to eq(:unknown)
  end

  # @spec OPERATOR-INBOX-002L
  it "recognizes persisted questions when the current hold has no producer reason" do
    issue = create(:issue, project:, paid_state: "manual_review", needs_input_questions: [ "What should this enhancement do?" ])

    expect(described_class.call(issue:).kind).to eq(:enhancement)
  end

  # @spec OPERATOR-INBOX-002L
  it "recognizes the queue-time enhancement round-limit reason" do
    issue = create(:issue, project:, paid_state: "manual_review",
      manual_review_reason: "Paid reached the configured enhancement-round limit.")

    expect(described_class.call(issue:).kind).to eq(:enhancement)
  end

  # @spec OPERATOR-INBOX-002L
  it "recognizes the enhancement activity's configured round-limit reason" do
    issue = create(:issue, project:, paid_state: "manual_review",
      manual_review_reason: "Paid reached the configured limit of 7 enhancement re-evaluation rounds for this issue.")

    expect(described_class.call(issue:).kind).to eq(:enhancement)
  end

  # @spec OPERATOR-INBOX-002L
  it "does not treat a historical enhancement run as provenance for a newer hold" do
    issue = create(:issue, project:)
    create(:agent_run, :completed, project:, issue:, goal: "enhance_issue", created_at: 1.day.ago)
    issue.update!(paid_state: "manual_review", manual_review_reason: "A newer producer needs operator review.")

    expect(described_class.call(issue:).kind).to eq(:unknown)
  end
end
