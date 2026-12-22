# frozen_string_literal: true

require "rails_helper"

RSpec.describe Inbox::ReconcileManualReviewRecovery do
  include_context "with stable project"

  let(:error) { "Container stopped" }
  let(:reason) do
    Inbox::ManualReviewRecovery.create_pr_reason(number: 91,
      error: error.presence || "The run stopped without a recorded reason.")
  end
  let(:source_issue) { create(:issue, project:, paid_state: "manual_review", manual_review_reason: reason) }
  let(:pull_request) do
    create(:issue, :pull_request, project:, parent_issue: source_issue,
      github_number: 91, pr_review_phase: "draft")
  end
  let(:producer) do
    create(:agent_run, :failed, project:, issue: source_issue, goal: "create_pr",
      pull_request_number: pull_request.github_number, error_message: error)
  end

  before do
    producer
    # Arrange the committed endpoint before its recovery callback executes.
    pull_request.update_columns(pr_review_phase: "ready")
  end

  # @spec OPERATOR-INBOX-002M
  it "clears an exact producer-owned hold after review readiness" do
    described_class.call(pull_request:)

    expect(source_issue.reload).to have_attributes(paid_state: "completed", manual_review_reason: nil)
    expect(producer.reload.status).to eq("failed")
  end

  # @spec OPERATOR-INBOX-002M
  it "clears an exact producer-owned hold after the draft closes" do
    pull_request.update_columns(github_state: "closed", pr_review_phase: "draft")

    described_class.call(pull_request:)

    expect(source_issue.reload.paid_state).to eq("completed")
  end

  # @spec OPERATOR-INBOX-002M
  it "preserves the hold when a stale ready snapshot has returned to draft recovery" do
    Issue.find(pull_request.id).update!(pr_review_phase: "restarted")

    described_class.call(pull_request:)

    expect(source_issue.reload).to have_attributes(paid_state: "manual_review", manual_review_reason: reason)
    expect(pull_request.reload.pr_review_phase).to eq("restarted")
  end

  # @spec OPERATOR-INBOX-002M
  it "preserves an independent reason extending the old producer prefix" do
    independent_reason = "#{reason} Owner approval is now required."
    source_issue.update!(manual_review_reason: independent_reason)

    described_class.call(pull_request:)

    expect(source_issue.reload).to have_attributes(
      paid_state: "manual_review", manual_review_reason: independent_reason
    )
  end

  # @spec OPERATOR-INBOX-002M
  it "does not clear a reason without a matching terminal producer" do
    producer.update!(status: "completed")

    described_class.call(pull_request:)

    expect(source_issue.reload).to have_attributes(paid_state: "manual_review", manual_review_reason: reason)
  end

  # @spec OPERATOR-INBOX-002M
  it "uses the matching producer when the parent link is absent" do
    pull_request.update!(parent_issue: nil)

    described_class.call(pull_request:)

    expect(source_issue.reload.paid_state).to eq("completed")
  end

  context "with a truncated producer reason" do
    let(:error) { "x" * 600 }

    # @spec OPERATOR-INBOX-002M
    it "clears only the canonical bounded reason" do
      expect(reason.length).to eq(500)

      described_class.call(pull_request:)

      expect(source_issue.reload.paid_state).to eq("completed")
    end
  end

  context "without a recorded error" do
    let(:error) { nil }

    # @spec OPERATOR-INBOX-002M
    it "recognizes the producer's canonical fallback" do
      described_class.call(pull_request:)

      expect(source_issue.reload.paid_state).to eq("completed")
    end
  end
end
