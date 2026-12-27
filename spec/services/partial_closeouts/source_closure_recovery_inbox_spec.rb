# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::SourceClosureRecoveryInbox do
  let(:account) { create(:account) }
  let(:project) { create(:project, account:) }
  let(:run) { create(:agent_run, project:, status: "waiting_recovery", branch_name: "paid/source", result_commit_sha: "a" * 40) }

  def set_recovery(attributes)
    run.update!(reconciliation: { "source_closure_recovery" => attributes })
  end

  # @spec PARTIAL-CLOSEOUT-072 OPERATOR-INBOX-031
  it "publishes one actionable original-run notification for repeated blocked observations" do
    set_recovery("failure_category" => "branch_mismatch")

    2.times { described_class.reconcile!(agent_run: run.reload) }

    notification = Notification.find_by!(source: described_class::SOURCE, subject: run)
    expect(Notification.where(source: described_class::SOURCE, subject: run)).to contain_exactly(notification)
    expect(notification).to have_attributes(account:, blocking: true, severity: "error")
    expect(notification.metadata).to include("agent_run_id" => run.id, "revision" => "a" * 40,
      "failure_category" => "branch_mismatch")
  end

  # @spec PARTIAL-CLOSEOUT-073
  it "exposes the bounded publication revision observation" do
    set_recovery("failure_category" => "branch_mismatch", "revision_observation" => {
      "expected_head_sha" => "a" * 40, "observed_head_sha" => "b" * 40, "comparison" => "moved"
    })

    described_class.reconcile!(agent_run: run.reload)

    notification = Notification.find_by!(source: described_class::SOURCE, subject: run)
    expect(notification.metadata).to include("revision_observation" => {
      "expected_head_sha" => "a" * 40, "observed_head_sha" => "b" * 40, "comparison" => "moved"
    })
  end

  # @spec PARTIAL-CLOSEOUT-072 OPERATOR-INBOX-031
  it "reconciles an existing blocker when recovery is scheduled, claimed, or completed" do
    set_recovery("failure_category" => "branch_mismatch")
    described_class.reconcile!(agent_run: run.reload)

    set_recovery("failure_category" => "branch_mismatch", "claimed_at" => Time.current.iso8601)
    described_class.reconcile!(agent_run: run.reload)
    expect(Notification.find_by!(source: described_class::SOURCE, subject: run).resolved_at).to be_present

    set_recovery("failure_category" => "branch_mismatch", "next_retry_at" => 10.minutes.from_now.iso8601)
    described_class.reconcile!(agent_run: run.reload)
    expect(Notification.find_by!(source: described_class::SOURCE, subject: run).resolved_at).to be_present

    run.update!(status: "completed")
    described_class.reconcile!(agent_run: run.reload)
    expect(Notification.find_by!(source: described_class::SOURCE, subject: run).resolved_at).to be_present
  end

  # @spec PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-072 OPERATOR-INBOX-031
  it "keeps an expired claim actionable" do
    set_recovery("failure_category" => "timeout",
      "claimed_at" => (PartialCloseouts::SourceClosureRecovery::RETRY_DELAY + 1.second).ago.iso8601)

    described_class.reconcile!(agent_run: run.reload)

    notification = Notification.find_by!(source: described_class::SOURCE, subject: run)
    expect(notification.resolved_at).to be_nil
    expect(notification.metadata).to include("recovery_state" => "waiting")
  end
end
