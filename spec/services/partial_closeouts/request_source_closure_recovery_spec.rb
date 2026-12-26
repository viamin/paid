# frozen_string_literal: true

require "rails_helper"

RSpec.describe PartialCloseouts::RequestSourceClosureRecovery do
  let(:account) { create(:account) }
  let(:user) { create(:user, :member, account:) }
  let(:project) { create(:project, source_closure_automatic_max_attempts: 3, source_closure_operator_max_attempts: 1, account:, created_by: user) }
  let(:issue) { create(:issue, project:) }
  let(:run) { create(:agent_run, project:, issue:, status: "waiting_recovery", branch_name: "paid/source-closure", result_commit_sha: "a" * 40) }

  # @spec PARTIAL-CLOSEOUT-065
  it "records the accepted request with pinned source identity and queue provenance" do
    result = described_class.call(agent_run: run, actor: user, boundary: "mcp")

    expect(result).to be_queued
    event = AccountActivityEvent.last
    expect(event).to have_attributes(
      account: account,
      actor: user,
      subject: run,
      action: "agent_run.source_closure_recovery_requested"
    )
    expect(event.metadata).to include(
      "agent_run_id" => run.id,
      "project_name" => project.name,
      "branch_name" => "paid/source-closure",
      "result_commit_sha" => "a" * 40,
      "source_closure_commit_sha" => "a" * 40,
      "request_phase" => "requested",
      "request_boundary" => "mcp"
    )
    expect(event.metadata.fetch("queue_job_id")).to be_present
  end

  # @spec PARTIAL-CLOSEOUT-065
  it "reports an audit persistence failure without enqueueing a duplicate job" do
    allow(Audit::RecordEvent).to receive(:call).and_raise(ActiveRecord::RecordInvalid.new(AccountActivityEvent.new))

    result = nil
    expect { result = described_class.call(agent_run: run, actor: user, boundary: "ui") }
      .to have_enqueued_job(SourceClosureRecoveryJob).with(run.id, operator_id: user.id).once

    expect(result).to be_queued_without_audit
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-065
  it "does not record an accepted request when enqueueing is refused" do
    allow(SourceClosureRecoveryJob).to receive(:perform_later).with(run.id, operator_id: user.id).and_return(false)

    result = described_class.call(agent_run: run, actor: user, boundary: "ui")

    expect(result).to be_enqueue_failed
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "refuses an exhausted operator recovery before it can enter the queue" do
    run.update!(reconciliation: { "source_closure_recovery" => {
      "operator_recovery_attempt" => 1,
      "stop_reason" => "operator_recovery_budget_exhausted"
    } })

    result = described_class.call(agent_run: run, actor: user, boundary: "ui")

    expect(result).to be_not_admitted
    expect(result.reason).to eq("operator_recovery_budget_exhausted")
    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "retains a denied disposition on the original run" do
    project.update!(paused: true)

    result = described_class.call(agent_run: run, actor: user, boundary: "ui")

    expect(result).to be_not_admitted
    expect(result.reason).to eq("operator_recovery_paused")
    expect(run.reload.reconciliation.dig("source_closure_recovery", "stop_reason")).to eq("operator_recovery_paused")
    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "keeps a claimed recovery's own disposition when the request is refused" do
    run.update!(reconciliation: { "source_closure_recovery" => {
      "claimed_at" => Time.current.iso8601, "recovery_attempt" => 1
    } })

    result = described_class.call(agent_run: run, actor: user, boundary: "ui")

    expect(result).to be_not_admitted
    expect(result.reason).to eq("operator_recovery_claimed")
    expect(run.reload.reconciliation.dig("source_closure_recovery", "stop_reason")).to be_nil
    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
  end

  # @spec PARTIAL-CLOSEOUT-065
  it "rejects a state change that wins the acceptance lock" do
    AgentRun.find(run.id).update!(status: "completed")

    result = described_class.call(agent_run: run, actor: user, boundary: "ui")

    expect(result).to be_not_waiting
    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-066 PARTIAL-CLOSEOUT-072
  it "refuses a spent operator allowance before queueing a request" do
    run.update!(reconciliation: { "source_closure_recovery" => {
      "failure_category" => "branch_mismatch", "operator_recovery_attempt" => 1
    } })

    result = described_class.call(agent_run: run, actor: user, boundary: "ui")

    expect(result).to be_not_admitted
    expect(result.reason).to eq("operator_recovery_budget_exhausted")
    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
  end
end
