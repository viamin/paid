# frozen_string_literal: true

require "rails_helper"

# @spec PARTIAL-CLOSEOUT-045
RSpec.describe Tools::RetrySourceClosure do
  let(:account) { create(:account) }
  let(:user) { create(:user, :member, account:) }
  let(:session) { create(:chat_session, account:, created_by: user) }
  let(:project) { create(:project, source_closure_automatic_max_attempts: 3, source_closure_operator_max_attempts: 1, account:) }
  let(:run) { create(:agent_run, project:, issue: create(:issue, project:), status: "waiting_recovery", result_commit_sha: "a" * 40) }
  let(:tool) { described_class.new(user:, session:) }

  it "advertises a confirmed write tool through chat and MCP" do
    klass = Tools::Registry.find("retry_source_closure")
    expect(klass).to be_present
    expect(klass.mcp_available?).to be(true)
    expect(klass.write_operation?).to be(true)
    expect(klass.input_schema[:required]).to include("confirmed")
  end

  # @spec PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-065
  it "queues only post-processing for the same run and audits the accepted request" do
    result = nil
    expect { result = tool.call(agent_run_id: run.id, confirmed: true) }
      .to have_enqueued_job(SourceClosureRecoveryJob).with(run.id, operator_id: user.id)
    expect(run.reload.status).to eq("waiting_recovery")
    expect(project.agent_runs.count).to eq(1)
    expect(result).to include(
      request_status: :queued,
      admitted: false,
      executed: false,
      audit_persisted: true
    )
    event = AccountActivityEvent.last
    expect(event).to have_attributes(action: "agent_run.source_closure_recovery_requested", account:, actor: user, subject: run)
    expect(event.metadata).to include("request_boundary" => "mcp", "request_phase" => "requested",
      "result_commit_sha" => "a" * 40)
  end

  it "rejects a request without confirmation" do
    expect { tool.call(agent_run_id: run.id) }.to raise_error(ArgumentError, /Confirmation required/)
    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  it "rejects completed runs" do
    run.update!(status: "completed")
    expect { tool.call(agent_run_id: run.id, confirmed: true) }.to raise_error(ArgumentError, /not waiting/)
    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-065
  it "refuses a state transition before shared request acceptance" do
    allow(PartialCloseouts::RequestSourceClosureRecovery).to receive(:call).and_wrap_original do |original, **arguments|
      AgentRun.find(arguments.fetch(:agent_run).id).update!(status: "completed")
      original.call(**arguments)
    end

    expect { tool.call(agent_run_id: run.id, confirmed: true) }.to raise_error(ArgumentError, /not waiting/)
    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  it "rejects a run outside the user's tenant" do
    foreign_run = create(:agent_run, status: "waiting_recovery")
    expect { tool.call(agent_run_id: foreign_run.id, confirmed: true) }.to raise_error(ActiveRecord::RecordNotFound)
    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  it "enforces the run policy before enqueueing" do
    viewer = create(:user, :viewer, account:)
    tool = described_class.new(user: viewer, session:)
    expect { tool.call(agent_run_id: run.id, confirmed: true) }.to raise_error(Pundit::NotAuthorizedError)
    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  it "reports enqueue refusal" do
    job = instance_double(SourceClosureRecoveryJob, successfully_enqueued?: false)
    allow(SourceClosureRecoveryJob).to receive(:perform_later).with(run.id, operator_id: user.id).and_return(job)
    expect { tool.call(agent_run_id: run.id, confirmed: true) }.to raise_error(ArgumentError, /could not be queued/)
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "reports exhausted recovery authority without queueing another job" do
    run.update!(reconciliation: { "source_closure_recovery" => {
      "operator_recovery_attempt" => 1,
      "stop_reason" => "operator_recovery_budget_exhausted"
    } })

    expect { tool.call(agent_run_id: run.id, confirmed: true) }
      .to raise_error(ArgumentError, /Operator recovery budget exhausted/)

    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
  end

  it "reports an aborted enqueue" do
    allow(SourceClosureRecoveryJob).to receive(:perform_later).with(run.id, operator_id: user.id).and_return(false)
    expect { tool.call(agent_run_id: run.id, confirmed: true) }.to raise_error(ArgumentError, /could not be queued/)
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "returns a request receipt without representing queued work as admitted" do
    run.update!(reconciliation: { "source_closure_recovery" => { "failure_category" => "branch_mismatch" } })

    result = tool.call(agent_run_id: run.id, confirmed: true)

    expect(result).to include(queued: true, admitted: false)
    expect(result.fetch(:message)).to include("admission and execution remain pending")
  end

  # @spec PARTIAL-CLOSEOUT-065
  it "reports an accepted but unaudited request without retrying the job" do
    allow(Audit::RecordEvent).to receive(:call).and_raise(ActiveRecord::RecordInvalid.new(AccountActivityEvent.new))

    result = nil
    expect { result = tool.call(agent_run_id: run.id, confirmed: true) }
      .to have_enqueued_job(SourceClosureRecoveryJob).with(run.id, operator_id: user.id).once

    expect(result).to include(queued: true, audit_persisted: false)
    expect(result).to include(request_status: :queued_without_audit)
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "exposes bounded recovery diagnostics and current admission without arbitrary reconciliation data" do
    run.update!(reconciliation: { "source_closure_recovery" => {
      "failed_step" => "assess_source_closure", "commit_sha" => "a" * 40,
      "failure_category" => "timeout", "attempts" => 3, "private_payload" => "sensitive"
    }, "assessment" => { "raw_output" => "sensitive" } })
    project.update!(scheduler_paused_at: Time.current)
    result = Tools::GetAgentRun.new(user:, session:).call(agent_run_id: run.id)
    expect(result.fetch(:source_closure_recovery)).to include(
      "failed_step" => "assess_source_closure", "commit_sha" => "a" * 40,
      "failure_category" => "timeout", "attempts" => 3,
      "admission_reason" => "operator_recovery_paused", "action" => "none"
    )
    expect(result).not_to have_key(:reconciliation)
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "exposes the current admission disposition separately from queued work" do
    run.update!(reconciliation: { "source_closure_recovery" => {
      "failed_step" => "assess_source_closure", "operator_recovery_attempt" => 1,
      "stop_reason" => "operator_recovery_budget_exhausted"
    } })

    result = Tools::GetAgentRun.new(user:, session:).call(agent_run_id: run.id)

    expect(result.fetch(:source_closure_recovery_admission)).to eq(
      allowed: false, reason: "operator_recovery_budget_exhausted"
    )
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "inspects the admission disposition without consuming the cost budget alert" do
    budget = create(:cost_budget, :daily, project:, limit_cents: 10_000, current_usage_cents: 8_500)
    run.update!(reconciliation: { "source_closure_recovery" => { "failed_step" => "assess_source_closure" } })

    result = Tools::GetAgentRun.new(user:, session:).call(agent_run_id: run.id)

    expect(result.fetch(:source_closure_recovery_admission)).to eq(allowed: true, reason: nil)
    expect(budget.reload.alert_sent_at).to be_nil
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "queues a request without consuming the cost budget alert" do
    budget = create(:cost_budget, :daily, project:, limit_cents: 10_000, current_usage_cents: 8_500)

    expect { tool.call(agent_run_id: run.id, confirmed: true) }
      .to have_enqueued_job(SourceClosureRecoveryJob).with(run.id, operator_id: user.id)

    expect(budget.reload.alert_sent_at).to be_nil
  end
end
