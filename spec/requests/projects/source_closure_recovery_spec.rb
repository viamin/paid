# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Source-closure recovery" do
  let(:user) { create(:user) }
  let(:project) { create(:project, source_closure_automatic_max_attempts: 3, source_closure_operator_max_attempts: 1, account: user.account, created_by: user) }
  let(:run) { create(:agent_run, project:, issue: create(:issue, project:), status: "waiting_recovery") }

  it "requires the operator to confirm the observed head before queueing" do # @spec AGENT-RETRY-020
    sign_in user
    run.update!(reconciliation: { "source_closure_recovery" => { "failure_category" => "branch_mismatch",
      "revision_observation" => { "comparison" => "moved", "observed_head_sha" => "b" * 40 } } })
    get project_agent_run_path(project, run)
    expect(response.body).to include("Assess observed revision #{'b' * 40}")
    expect {
      post retry_source_closure_project_agent_run_path(project, run), params: { observed_revision: "a" * 40 }
    }.not_to have_enqueued_job(SourceClosureRecoveryJob)
    expect {
      post retry_source_closure_project_agent_run_path(project, run), params: { observed_revision: "b" * 40 }
    }.to have_enqueued_job(SourceClosureRecoveryJob).with(run.id, operator_id: user.id, observed_revision: "b" * 40)
  end

  it "offers an authorized unpause without toggling an already resumed issue" do # @spec AGENT-RETRY-020
    sign_in user
    labels_url = %r{\Ahttps://api\.github\.com/repos/#{Regexp.escape(project.full_name)}/issues/\d+/labels}
    stub_request(:post, labels_url).to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })
    stub_request(:delete, labels_url).to_return(status: 204)
    run.update!(reconciliation: { "source_closure_recovery" => { "failure_category" => "branch_mismatch" } })
    run.issue.update!(paused: true)
    get project_agent_run_path(project, run)
    expect(response.body).to include("Unpause issue for recovery")
    2.times do
      post toggle_pause_project_issue_path(project, run.issue), params: { resume_only: "1" }
    end
    expect(run.issue.reload).not_to be_paused
    get project_agent_run_path(project, run)
    expect(response.body).to include("Request source-closure assessment retry")
  end

  # @spec PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-065
  it "loads the run, queues recovery, and records the accepted request for an authorized operator" do
    sign_in user

    expect {
      post retry_source_closure_project_agent_run_path(project, run)
    }.to have_enqueued_job(SourceClosureRecoveryJob).with(run.id, operator_id: user.id)

    expect(response).to redirect_to(project_agent_run_path(project, run))
    expect(flash[:notice]).to include("without rerunning coding")
    event = AccountActivityEvent.last
    expect(event).to have_attributes(action: "agent_run.source_closure_recovery_requested", account: user.account,
      actor: user, subject: run)
    expect(event.metadata).to include("request_boundary" => "ui", "request_phase" => "requested",
      "result_commit_sha" => run.result_commit_sha)
  end

  # @spec PARTIAL-CLOSEOUT-044 PARTIAL-CLOSEOUT-045
  it "shows recovery guidance when job enqueueing is aborted" do
    sign_in user
    allow(SourceClosureRecoveryJob).to receive(:perform_later).with(run.id, operator_id: user.id).and_return(false)

    post retry_source_closure_project_agent_run_path(project, run)

    expect(response).to redirect_to(project_agent_run_path(project, run))
    expect(flash[:alert]).to include("could not be queued")
    expect(run.reload.status).to eq("waiting_recovery")
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "reports an exhausted operator allowance without queueing another recovery" do
    sign_in user
    run.update!(reconciliation: { "source_closure_recovery" => {
      "operator_recovery_attempt" => 1,
      "stop_reason" => "operator_recovery_budget_exhausted"
    } })

    expect {
      post retry_source_closure_project_agent_run_path(project, run)
    }.not_to have_enqueued_job(SourceClosureRecoveryJob)

    expect(response).to redirect_to(project_agent_run_path(project, run))
    expect(flash[:alert]).to include("not admitted", "Operator recovery budget exhausted")
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-065
  it "does not audit a request for a run that is no longer waiting" do
    sign_in user
    run.update!(status: "completed")

    post retry_source_closure_project_agent_run_path(project, run)

    expect(response).to redirect_to(project_agent_run_path(project, run))
    expect(flash[:alert]).to include("not waiting")
    expect(SourceClosureRecoveryJob).not_to have_been_enqueued
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-065
  it "reports a state transition before shared request acceptance" do
    sign_in user
    allow(PartialCloseouts::RequestSourceClosureRecovery).to receive(:call).and_wrap_original do |original, **arguments|
      AgentRun.find(arguments.fetch(:agent_run).id).update!(status: "completed")
      original.call(**arguments)
    end

    expect {
      post retry_source_closure_project_agent_run_path(project, run)
    }.not_to have_enqueued_job(SourceClosureRecoveryJob)

    expect(flash[:alert]).to include("not waiting")
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-065
  it "reports a queued but unaudited request without a duplicate enqueue" do
    sign_in user
    allow(Audit::RecordEvent).to receive(:call).and_raise(ActiveRecord::RecordInvalid.new(AccountActivityEvent.new))

    expect {
      post retry_source_closure_project_agent_run_path(project, run)
    }.to have_enqueued_job(SourceClosureRecoveryJob).with(run.id, operator_id: user.id).once

    expect(response).to redirect_to(project_agent_run_path(project, run))
    expect(flash[:alert]).to include("queued, but its audit record could not be saved", "Do not retry")
    expect(AccountActivityEvent.where(action: "agent_run.source_closure_recovery_requested")).to be_empty
  end

  # @spec PARTIAL-CLOSEOUT-044 PARTIAL-CLOSEOUT-045
  it "shows waiting diagnostics and the manual recovery action" do
    sign_in user
    run.update!(reconciliation: { "source_closure_recovery" => {
      "failed_step" => "assess_source_closure", "failure_category" => "timeout",
      "next_retry_at" => 10.minutes.from_now.iso8601
    } })

    get project_agent_run_path(project, run)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Waiting Recovery", "Scheduled: source-closure assessment")
    expect(response.body).to include("Assess source closure", "Timeout", "Automatic recovery", "Scheduled")
    expect(response.body).not_to include("Request source-closure assessment retry")
  end

  # @spec PARTIAL-CLOSEOUT-061
  it "shows the actionable stop reason instead of a completed retry" do
    sign_in user
    run.update!(reconciliation: { "source_closure_recovery" => {
      "failed_step" => "assess_source_closure", "failure_category" => "timeout",
      "stop_reason" => "automatic_recovery_budget_exhausted", "automatic_recovery_attempt" => 3, "next_retry_at" => nil
    } })

    get project_agent_run_path(project, run)

    expect(response.body).to include("Automatic recovery budget exhausted")
    expect(response.body).not_to include("Next retry</dt><dd>Completed")
  end

  # @spec PARTIAL-CLOSEOUT-072
  it "shows an unscheduled branch mismatch as preserved work with an eligible operator action" do
    sign_in user
    run.update!(reconciliation: { "source_closure_recovery" => {
      "failed_step" => "assess_source_closure", "failure_category" => "branch_mismatch",
      "next_retry_at" => nil, "stop_reason" => nil
    } })

    get project_agent_run_path(project, run)

    expect(response.body).to include("Branch mismatch: source-closure assessment", "Automatic recovery", "Not scheduled",
      "Request source-closure assessment retry")
    expect(response.body).not_to include("Completed")
  end

  # @spec PARTIAL-CLOSEOUT-066
  it "retains a denied request's disposition on the run" do
    sign_in user
    project.update!(paused: true)

    post retry_source_closure_project_agent_run_path(project, run)

    expect(flash[:alert]).to include("not admitted", "Operator recovery paused")
    expect(run.reload.reconciliation.dig("source_closure_recovery", "stop_reason")).to eq("operator_recovery_paused")

    get project_agent_run_path(project, run)

    expect(response.body).to include("Operator recovery paused")
  end
end
