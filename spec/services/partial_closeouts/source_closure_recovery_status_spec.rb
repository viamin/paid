# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::SourceClosureRecoveryStatus do
  let(:account) { create(:account) }
  let(:operator) { create(:user, :member, account:) }
  let(:project) { create(:project, source_closure_automatic_max_attempts: 3, source_closure_operator_max_attempts: 1, account:, created_by: operator) }
  let(:run) { create(:agent_run, project:, issue: create(:issue, project:), status: "waiting_recovery", branch_name: "paid/source", result_commit_sha: "a" * 40) }

  def status_for(recovery = nil, actor: operator, **attributes)
    recovery ||= attributes
    run.update!(reconciliation: { "source_closure_recovery" => recovery })
    described_class.for(agent_run: run.reload, actor:)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "distinguishes a scheduled retry, an active claim, blocked recovery, and completed recovery" do
    scheduled = status_for({ "next_retry_at" => 10.minutes.from_now.iso8601 })
    claimed = status_for({ "claimed_at" => Time.current.iso8601 })
    blocked = status_for({ "stop_reason" => "automatic_recovery_budget_exhausted" })
    run.update!(status: "completed")
    completed = described_class.for(agent_run: run.reload, actor: operator)

    expect(scheduled).to have_attributes(state: "scheduled", automatic_retry: true, action: "wait")
    expect(claimed).to have_attributes(state: "claimed", automatic_retry: false, action: "wait")
    expect(blocked).to have_attributes(state: "blocked", automatic_retry: false, action: "request_operator_recovery")
    expect(completed).to have_attributes(state: "completed", automatic_retry: false, action: "none")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "keeps failed and cancelled runs inactive with preserved-work guidance" do
    status_for("failure_category" => "timeout")
    run.update!(status: "failed")
    failed = described_class.for(agent_run: run.reload, actor: operator)
    run.update!(status: "cancelled")
    cancelled = described_class.for(agent_run: run.reload, actor: operator)

    expect(failed).to have_attributes(state: "inactive", automatic_retry: false, action: "none")
    expect(failed.guidance).to include("failed", "Preserved work remains", "no recovery action is available")
    expect(cancelled).to have_attributes(state: "inactive", automatic_retry: false, action: "none")
    expect(cancelled.guidance).to include("cancelled", "Preserved work remains", "no recovery action is available")
  end

  # @spec PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-072
  it "treats an expired claim as historical and exposes current operator admission" do
    expired = status_for("failure_category" => "timeout",
      "claimed_at" => (PartialCloseouts::SourceClosureRecovery::RETRY_DELAY + 1.second).ago.iso8601)

    expect(expired).to have_attributes(state: "waiting", automatic_retry: false,
      action: "request_operator_recovery", admission_reason: nil)
    expect(expired.guidance).to include("No automatic retry is scheduled")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "keeps a branch mismatch and legacy partial metadata waiting rather than inferring completion" do
    mismatch = status_for({ "failure_category" => "branch_mismatch", "next_retry_at" => nil, "stop_reason" => nil })
    scheduled_mismatch = status_for({ "failure_category" => "branch_mismatch", "next_retry_at" => 10.minutes.from_now.iso8601 })
    claimed_mismatch = status_for({ "failure_category" => "branch_mismatch", "claimed_at" => Time.current.iso8601 })
    legacy = status_for({ "failure_category" => "timeout", "next_retry_at" => nil, "stop_reason" => nil })

    expect(mismatch).to have_attributes(state: "branch_mismatch", automatic_retry: false, action: "request_operator_recovery")
    expect(scheduled_mismatch).to have_attributes(state: "scheduled", automatic_retry: true, action: "wait")
    expect(claimed_mismatch).to have_attributes(state: "claimed", automatic_retry: false, action: "wait")
    expect(legacy).to have_attributes(state: "waiting", automatic_retry: false, action: "request_operator_recovery")
    expect(legacy.guidance).to include("No automatic retry is scheduled")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "reports spent and remaining automatic and operator allowances without renewing either" do
    available = status_for({ "automatic_recovery_attempt" => 3, "operator_recovery_attempt" => 0,
      "stop_reason" => "automatic_recovery_budget_exhausted" })
    spent = status_for({ "automatic_recovery_attempt" => 3, "operator_recovery_attempt" => 1,
      "stop_reason" => "automatic_recovery_budget_exhausted" })

    expect(available).to have_attributes(automatic_attempts: 3, automatic_remaining: 0,
      operator_attempts: 0, operator_remaining: 1, action: "request_operator_recovery")
    expect(spent).to have_attributes(operator_remaining: 0, action: "none")
    expect(spent.guidance).to include("operator recovery allowance is exhausted")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "retains current admission denial reasons and gives their release conditions" do
    viewer = create(:user, :viewer, account:)
    denied = status_for({ "failure_category" => "timeout" }, actor: viewer)
    project.update!(scheduler_paused_at: Time.current)
    paused = status_for({ "failure_category" => "timeout" })
    project.update!(scheduler_paused_at: nil)
    run.issue.update!(github_creator_login: "untrusted-user")
    untrusted = status_for({ "failure_category" => "timeout" })
    run.issue.update!(github_creator_login: "viamin")
    create(:cost_budget, :hard_stop, project:, current_usage_cents: 100_000)
    over_budget = status_for({ "failure_category" => "timeout" })

    expect(denied).to have_attributes(action: "none", admission_reason: "operator_recovery_authorization_withdrawn")
    expect(denied.guidance).to include("grant this operator permission to run agents")
    expect(paused).to have_attributes(action: "none", admission_reason: "operator_recovery_paused")
    expect(paused.guidance).to include("Resume the paused account, project, or issue")
    expect(untrusted).to have_attributes(action: "none", admission_reason: "operator_recovery_source_untrusted")
    expect(untrusted.guidance).to include("trusted-user allowlist")
    expect(over_budget).to have_attributes(action: "none", admission_reason: "operator_recovery_cost_budget_exhausted")
    expect(over_budget.guidance).to include("Increase or reset the project's hard cost budget")
  end
end
