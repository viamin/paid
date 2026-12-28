# frozen_string_literal: true

require "rails_helper"

RSpec.describe Inbox::Queue do
  include_context "with stable inbox project"

  def recovery_notification
    run = create(:agent_run, project:, status: "waiting_recovery", reconciliation: {
      "source_closure_recovery" => {
        "automatic_recovery_attempt" => 3, "operator_recovery_attempt" => 1,
        "stop_reason" => "operator_recovery_budget_exhausted"
      }
    })
    create(:notification, account:, subject: run, severity: :error, blocking: true,
      source: PartialCloseouts::SourceClosureRecoveryInbox::SOURCE,
      description: "The operator recovery allowance is exhausted.",
      metadata: { "recommended_action" => "The operator recovery allowance is exhausted.",
        "remediation_steps" => [ "The operator recovery allowance is exhausted." ] })
  end

  # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061 PARTIAL-CLOSEOUT-072
  it "projects current recovery allowance instead of stale notification text without changing notification history" do
    project.update!(source_closure_operator_max_attempts: 1)
    notifications = Array.new(2) { recovery_notification }
    project.update!(source_closure_operator_max_attempts: 5)
    before = notifications.map { |notification| notification.reload.attributes }
    expect(PartialCloseouts::SourceClosureRecovery).not_to receive(:project_limits)

    entries = described_class.call(user:, kind: described_class::ACTION_REQUIRED_KIND)

    expect(entries.size).to eq(2)
    entries.each do |entry|
      expect(entry.summary).to include("current recovery limit permits another assessment request")
      expect(entry.tasks).to eq([ entry.summary ])
    end
    expect(notifications.map { |notification| notification.reload.attributes }).to eq(before)
  end
end
