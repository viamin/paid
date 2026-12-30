# frozen_string_literal: true

require "rails_helper"
require "ostruct"

RSpec.describe ReviewThreads::RetryVerificationJob do # @spec FOCUSED-RUN-020
  include ActiveSupport::Testing::TimeHelpers

  let(:project) { create(:project, auto_scan_prs: true, allowed_github_usernames: [ "viamin" ]) }
  let(:pr) do
    create(:issue, :pull_request, project:, github_number: 42, github_creator_login: "viamin",
      github_state: "open", labels: [ "paid-automation" ], pr_review_phase: "restarted")
  end
  let(:thread) { { id: "thread", is_resolved: false, comments: [ { author: "viamin", body: "Check input" } ] } }
  let(:versions) { ReviewThreads::FollowupAssessment.versions_for([ thread ], project:) }
  let(:state) do
    { "status" => "unavailable", "reason" => "github_unavailable", "head_sha" => "head",
      "thread_versions" => versions, "recorded_at" => 2.minutes.ago.iso8601 }
  end
  let!(:run) do
    create(:agent_run, project:, issue: pr, goal: "create_pr", source_pull_request_number: 42,
      status: "no_output", error_message: "no_changes", focus: "review_feedback",
      external_metadata: { "review_thread_assessment" => state, "pre_run_head_sha" => "head" })
  end
  let(:client) { instance_double(GithubClient) }
  let(:temporal_client) { instance_double(Temporalio::Client) }

  before do
    allow(Paid).to receive(:temporal_client).and_return(temporal_client)
    allow(GithubClient).to receive(:new).and_return(client)
    allow(client).to receive_messages(pull_request_ref_oids: { head: "head", base: "base" }, review_threads: [ thread ],
      detailed_compare_files: [ { filename: "app/input.rb", patch: "+validate(input)" } ])
    allow(Llm::Request).to receive(:call).and_return(instance_double(AgentHarness::Response, success?: true,
      output: { authorized: true, head_sha: "head", resolutions: [] }.to_json, exit_code: 0, metadata: {}))
  end

  # @spec FOCUSED-RUN-020 FOCUSED-RUN-021
  shared_examples "an admitted verification retry" do
    [ "unavailable", "pending" ].each do |status|
      it "recovers an overdue #{status} assessment on the original run" do
        assessment = state.merge("status" => status, "recorded_at" => 1.hour.ago.iso8601)
        assessment["reason"] = "awaiting_assessment" if status == "pending"
        run.update!(external_metadata: run.external_metadata.merge("review_thread_assessment" => assessment))

        expect { 2.times { described_class.perform_now(run.id) } }.not_to change(AgentRun, :count)

        expect(Llm::Request).to have_received(:call).once
        expect(run.reload.external_metadata.dig(described_class::RETRY_KEY, "attempts")).to eq(1)
      end
    end
  end

  context "with only a trusted feature activation label" do
    before do
      project.update!(auto_scan_prs: false)
      label = project.feature_activation_label_for("auto_scan_prs")
      pr.update!(labels: [ label ])
      stub_label_event(pr, label)
    end

    it_behaves_like "an admitted verification retry"
  end

  context "with an external author and a trusted automation label" do
    before do
      pr.update!(github_creator_login: "contributor")
      stub_label_event(pr, project.automation_label_name)
    end

    it_behaves_like "an admitted verification retry"

    it "rechecks authorization without the run row lock held" do # @spec FOCUSED-RUN-020
      depths = []
      allow(client).to receive(:issue_events).with(project.full_name, pr.github_number) do
        depths << ActiveRecord::Base.connection.open_transactions
        [ OpenStruct.new(event: "labeled", label: OpenStruct.new(name: project.automation_label_name),
          actor: OpenStruct.new(login: "viamin"), created_at: 1.hour.ago) ]
      end
      outside_job = ActiveRecord::Base.connection.open_transactions

      described_class.perform_now(run.id)

      expect(depths).not_to be_empty
      expect(depths).to all(eq(outside_job))
      expect(run.reload.external_metadata.dig(described_class::RETRY_KEY, "attempts")).to eq(1)
    end
  end

  context "with an external author and a trusted feature label" do
    before do
      project.update!(auto_scan_prs: false)
      label = project.feature_activation_label_for("auto_scan_prs")
      pr.update!(github_creator_login: "contributor", labels: [ label ])
      stub_label_event(pr, label)
    end

    it_behaves_like "an admitted verification retry"
  end

  context "with a trusted catchall parent" do
    before do
      project.update!(auto_scan_prs: false)
      label = project.feature_activation_label_for("paid_in_full")
      parent = create(:issue, project:, labels: [ label ])
      pr.update!(parent_issue: parent, github_creator_login: "contributor", labels: [])
      stub_label_event(parent, label)
    end

    it_behaves_like "an admitted verification retry"
  end

  context "with a locally activated parent in ignored label mode" do
    before do
      project.update!(label_integration_mode: "ignored")
      parent = create(:issue, project:, paid_activation_state: "activated")
      pr.update!(parent_issue: parent, github_creator_login: "contributor", labels: [])
    end

    it_behaves_like "an admitted verification retry"
  end

  it "rejects an external author's label without trusted application" do # @spec FOCUSED-RUN-020
    pr.update!(github_creator_login: "contributor")
    stub_label_event(pr, project.automation_label_name, actor: "contributor")
    described_class.perform_now(run.id)
    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
  end

  it "rejects an untrusted feature label even on a trusted author's PR" do # @spec FOCUSED-RUN-020
    project.update!(auto_scan_prs: false)
    label = project.feature_activation_label_for("auto_scan_prs")
    pr.update!(labels: [ label ])
    stub_label_event(pr, label, actor: "contributor")
    described_class.perform_now(run.id)
    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
  end

  it "honors local deactivation even when the parent is activated" do # @spec FOCUSED-RUN-020
    project.update!(label_integration_mode: "ignored")
    parent = create(:issue, project:, paid_activation_state: "activated")
    pr.update!(parent_issue: parent, paid_activation_state: "deactivated")
    described_class.perform_now(run.id)
    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
  end

  it "keeps phase authorization mandatory for trusted feature activation" do # @spec FOCUSED-RUN-020
    FeatureFlags.enable!(:automation_phases, project:)
    project.update!(auto_scan_prs: false, automation_phase_settings: {
      "phases" => { "coding" => false }, "release" => false, "deployment" => false
    })
    label = project.feature_activation_label_for("auto_scan_prs")
    pr.update!(labels: [ label ])
    stub_label_event(pr, label)
    described_class.perform_now(run.id)
    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
  end

  it "surfaces a denied budget without spending verification attempts" do # @spec FOCUSED-RUN-021
    allow(CostBudgets::Check).to receive(:call).and_return({ allowed: false })
    described_class.perform_now(run.id)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
    expect(Notification.active.blocking.find_by!(subject: run, source: AgentRuns::AdmissionInbox::SOURCE).description).to include("budget")
  end

  it "does not claim a changed scope after checking the pending owner" do # @spec FOCUSED-RUN-021
    pending = state.merge("status" => "pending", "reason" => "model_request", "recorded_at" => 1.hour.ago.iso8601)
    run.update!(temporal_workflow_id: "owner", external_metadata: run.external_metadata.merge("review_thread_assessment" => pending))
    handle = instance_double(Temporalio::Client::WorkflowHandle)
    allow(temporal_client).to receive(:workflow_handle).and_return(handle)
    allow(handle).to receive(:describe) do
      run.update!(external_metadata: run.external_metadata.merge("review_thread_assessment" => pending.merge("head_sha" => "other")))
      instance_double(Temporalio::Client::WorkflowExecution::Description, status: Temporalio::Client::WorkflowExecutionStatus::FAILED)
    end
    described_class.perform_now(run.id)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
  end

  it "recovers an expired pending assessment once without starting coding" do # @spec FOCUSED-RUN-021
    pending = state.merge("status" => "pending", "reason" => "awaiting_assessment")
    run.update!(external_metadata: run.external_metadata.merge("review_thread_assessment" => pending))
    expect(described_class.due?(run)).to be false
    travel 15.minutes do
      expect { 2.times { described_class.perform_now(run.id) } }.not_to change(AgentRun, :count)
    end
    expect(Llm::Request).to have_received(:call).once
    expect(run.reload.external_metadata.dig(described_class::RETRY_KEY, "attempts")).to eq(1)
  end

  it "leaves a pending assessment with its running workflow owner" do # @spec FOCUSED-RUN-021
    pending = state.merge("status" => "pending", "reason" => "model_request", "recorded_at" => 1.hour.ago.iso8601)
    run.update!(temporal_workflow_id: "owner", external_metadata: run.external_metadata.merge("review_thread_assessment" => pending))
    handle = instance_double(Temporalio::Client::WorkflowHandle)
    allow(temporal_client).to receive(:workflow_handle).with("owner").and_return(handle)
    allow(handle).to receive(:describe).and_return(Struct.new(:status).new(Temporalio::Client::WorkflowExecutionStatus::RUNNING))
    described_class.perform_now(run.id)
    expect(handle).to have_received(:describe)
    expect(run.reload.external_metadata).not_to have_key(described_class::RETRY_KEY)
  end

  it "reassesses the original scope without creating a coding run or changing rounds" do
    expect { described_class.perform_now(run.id) }.not_to change(AgentRun, :count)
    expect(run.reload.status).to eq("no_output")
    expect(ReviewThreads::FollowupAssessment.recovery_evidence(run)).to include("source_run_id" => run.id)
    expect(pr.reload.draft_review_count).to eq(0)
  end

  it "retries timed-out verification within the shared allowance" do
    run.update!(external_metadata: run.external_metadata.merge(
      "review_thread_assessment" => state.merge("reason" => "verification_timeout")
    ))
    described_class.perform_now(run.id)
    expect(Llm::Request).to have_received(:call).once
    expect(ReviewThreads::FollowupAssessment.recovery_evidence(run.reload)).to include("source_run_id" => run.id)
  end

  it "rechecks a diff budget failure once even when the compact format still cannot fit" do
    run.update!(external_metadata: run.external_metadata.merge(
      "review_thread_assessment" => state.merge("reason" => "diff_budget_exceeded")
    ))
    allow(client).to receive(:detailed_compare_files).and_return([ { filename: "a" * 31_000, patch: "+change" } ])
    described_class.perform_now(run.id)
    travel 1.hour do
      described_class.perform_now(run.id)
    end
    expect(client).to have_received(:detailed_compare_files).once
    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.external_metadata.dig("review_thread_assessment", "reason")).to eq("diff_budget_exceeded")
  end

  it "uses the normal resolution checks for a supported finding" do
    response = { authorized: true, head_sha: "head", resolutions: [
      { thread_id: "thread", disposition: "already_fixed", rationale: "The input is validated." }
    ] }
    allow(Llm::Request).to receive(:call).and_return(instance_double(AgentHarness::Response, success?: true,
      output: response.to_json, exit_code: 0, metadata: {}))
    allow(client).to receive(:resolve_review_threads_batch).with([ "thread" ]).and_return(resolved: [ "thread" ], failed: [])
    described_class.perform_now(run.id)
    expect(client).to have_received(:resolve_review_threads_batch).once
    expect(run.reload.external_metadata.dig("review_thread_assessment", "resolution", "resolved_thread_ids")).to eq([ "thread" ])
  end

  it "bounds duplicate deliveries and backs off after transient failures" do
    allow(client).to receive(:detailed_compare_files).and_raise(GithubClient::ApiError.new("unavailable", status: 503))
    freeze_time do
      2.times { described_class.perform_now(run.id) }
      expect(client).to have_received(:detailed_compare_files).once
      travel 5.minutes
      described_class.perform_now(run.id)
      travel 15.minutes
      described_class.perform_now(run.id)
      travel 1.hour
      described_class.perform_now(run.id)
    end
    expect(client).to have_received(:detailed_compare_files).exactly(3).times
    expect(Llm::Request).not_to have_received(:call)
  end

  it "does not assess changed thread versions or a moved head" do
    allow(client).to receive(:review_threads).and_return([ thread.merge(comments: [ { author: "viamin", body: "New" } ]) ])
    described_class.perform_now(run.id)
    travel 5.minutes do
      allow(client).to receive_messages(pull_request_ref_oids: { head: "new", base: "base" }, review_threads: [ thread ])
      described_class.perform_now(run.id)
    end
    expect(Llm::Request).not_to have_received(:call)
    expect(run.reload.external_metadata.fetch("review_thread_assessment")).to eq(state)
  end

  it "does not act on a paused PR or a superseded follow-up" do
    pr.update!(auto_continue_paused: true)
    described_class.perform_now(run.id)
    pr.update!(auto_continue_paused: false)
    create(:agent_run, :queued, project:, issue: pr, source_pull_request_number: 42, goal: "create_pr")
    described_class.perform_now(run.id)
    expect(client).not_to have_received(:pull_request_ref_oids)
  end

  it "does not resolve feedback after automation is withdrawn during assessment" do
    allow(Llm::Request).to receive(:call) do
      pr.update!(auto_continue_paused: true)
      output = { authorized: true, head_sha: "head", resolutions: [
        { thread_id: "thread", disposition: "already_fixed", rationale: "The input is validated." }
      ] }.to_json
      instance_double(AgentHarness::Response, success?: true, output:, exit_code: 0, metadata: {})
    end
    allow(client).to receive(:resolve_review_threads_batch)
    described_class.perform_now(run.id)
    expect(client).not_to have_received(:resolve_review_threads_batch)
  end

  it "does not retry a permanent comparison failure or a missing activation label" do
    allow(client).to receive(:detailed_compare_files).and_raise(GithubClient::IncompleteComparisonError)
    pr.update!(labels: [])
    described_class.perform_now(run.id)
    expect(client).not_to have_received(:pull_request_ref_oids)
    pr.update!(labels: [ "paid-automation" ])
    described_class.perform_now(run.id)
    expect(described_class.due?(run.reload)).to be(false)
  end

  def stub_label_event(record, label, actor: "viamin")
    event = OpenStruct.new(event: "labeled", label: OpenStruct.new(name: label),
      actor: OpenStruct.new(login: actor), created_at: 1.hour.ago)
    allow(client).to receive(:issue_events).with(project.full_name, record.github_number).and_return([ event ])
  end
end
