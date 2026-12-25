# frozen_string_literal: true

require "rails_helper"

RSpec.describe Workflows::SourceClosureRecoveryWorkflow do
  let(:workflow) { described_class.new }
  let(:input) do
    { agent_run_id: 42, project_id: 7, recovery_attempt: 1, goal: "create_feature", commit_sha: "a" * 40 }
  end
  let(:post_closeout_activities) do
    [
      Activities::ReconcilePartialCloseoutActivity,
      Activities::AdvancePartialCloseoutActivity,
      Activities::UpdateIssueWithPrActivity,
      Activities::RequestReviewActivity,
      Activities::CaptureScreenshotsActivity,
      Activities::DraftDecisionRecordActivity,
      Activities::ChainLidPlanningActivity
    ]
  end

  before do
    allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    allow(Temporalio::Workflow).to receive(:patched).with("source-closure-recovery-post-pr-v1").and_return(true)
    allow(Temporalio::Workflow).to receive(:patched).with("source-closure-recovery-pinned-revision-v1").and_return(true)
    allow(Temporalio::Workflow).to receive(:patched).with("source-closure-recovery-auto-retry-v1").and_return(true)
  end

  def activity_error(cause, retry_state: Temporalio::Error::RetryState::NON_RETRYABLE_FAILURE)
    begin
      begin
        raise cause
      rescue
        raise Temporalio::Error::ActivityError.new(
          "activity failed", scheduled_event_id: 1, started_event_id: 2, identity: "worker-1",
          activity_type: "AssessSourceClosure", activity_id: "assessment-1", retry_state: retry_state
        )
      end
    rescue => error
      error
    end
  end

  def expect_assessment_activity_deadline
    expect(workflow).to have_received(:run_activity).with(
      Activities::AssessSourceClosureActivity,
      { agent_run_id: 42, extended_cli_budget: true }, timeout: 540,
      schedule_to_close_timeout: 1800,
      retry_policy: described_class::ASSESSMENT_RETRY_POLICY
    )
  end

  def moved_revision_result(expected:, observed:)
    { revision_mismatch: true, expected_head_sha: expected, observed_head_sha: observed,
      revision_comparison: "moved" }
  end

  def expect_revision_parked(expected:, observed:)
    expect(workflow).to have_received(:run_activity).with(
      Activities::ParkSourceClosureRecoveryActivity,
      hash_including(revision_observation: hash_including(
        expected_head_sha: expected, observed_head_sha: observed, comparison: "moved"
      )),
      timeout: 30, task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120
    )
  end

  # @spec PARTIAL-CLOSEOUT-044
  it "preserves the original assessment command when replaying an older history" do
    allow(Temporalio::Workflow).to receive(:patched).with("source-closure-recovery-cli-budget-v1").and_return(false)
    allow(workflow).to receive(:run_activity).and_return({})

    expect(workflow.send(:assess_source_closure_or_park, 42, false)).to be true
    expect(workflow).to have_received(:run_activity).with(
      Activities::AssessSourceClosureActivity, { agent_run_id: 42 }, timeout: 120,
      schedule_to_close_timeout: described_class::ASSESSMENT_SCHEDULE_TO_CLOSE_TIMEOUT,
      retry_policy: described_class::ASSESSMENT_RETRY_POLICY
    )
  end

  # @spec PARTIAL-CLOSEOUT-045
  it "continues through issue reconciliation and review publication after creating the PR" do
    calls = []
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      calls << activity
      case activity.name
      when "Activities::CreatePullRequestActivity"
        { pull_request_url: "https://github.com/o/r/pull/9", pull_request_number: 9 }
      when "Activities::ReconcilePartialCloseoutActivity"
        { gaps_remain: false }
      else
        {}
      end
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect(workflow.execute(input)).to include(recovered: true)
    expect(calls).to include(*post_closeout_activities)
    expect(workflow).to have_received(:run_activity).with(
      Activities::CreatePullRequestActivity,
      { agent_run_id: 42, expected_head_sha: "a" * 40 },
      timeout: 120
    )
  end

  # @spec PARTIAL-CLOSEOUT-045
  it "returns a force-pushed branch to visible recovery without publishing a PR" do
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      case activity.name
      when "Activities::CreatePullRequestActivity"
        { revision_mismatch: true, expected_head_sha: "a" * 40, observed_head_sha: "b" * 40,
          revision_comparison: "moved" }
      else
        {}
      end
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect(workflow.execute(input)).to include(waiting: true)
    expect(workflow).to have_received(:run_activity).with(
      Activities::ParkSourceClosureRecoveryActivity,
      { agent_run_id: 42, category: "branch_mismatch", attempts: 3, auto_retry: false,
        revision_observation: { expected_head_sha: "a" * 40, observed_head_sha: "b" * 40,
          comparison: "moved" } },
      timeout: 30, task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120
    )
    expect(workflow).not_to have_received(:run_activity).with(Activities::ReconcilePartialCloseoutActivity, any_args)
  end

  # @spec PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-073
  it "parks again when the authorized revision moves during reassessment" do
    input[:commit_sha] = "b" * 40
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      case activity.name
      when "Activities::CreatePullRequestActivity"
        moved_revision_result(expected: "b" * 40, observed: "c" * 40)
      else
        {}
      end
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect(workflow.execute(input)).to include(waiting: true)
    expect(workflow).to have_received(:run_activity).with(
      Activities::CreatePullRequestActivity,
      { agent_run_id: 42, expected_head_sha: "b" * 40 },
      timeout: 120
    )
    expect_revision_parked(expected: "b" * 40, observed: "c" * 40)
  end

  # @spec PARTIAL-CLOSEOUT-045
  it "replays branch-mismatch parking with its original activity input" do
    allow(Temporalio::Workflow).to receive(:patched).with("source-closure-recovery-auto-retry-v1").and_return(false)
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      activity == Activities::CreatePullRequestActivity ? { revision_mismatch: true } : {}
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect(workflow.execute(input)).to include(waiting: true)
    expect(workflow).to have_received(:run_activity).with(
      Activities::ParkSourceClosureRecoveryActivity,
      { agent_run_id: 42, category: "branch_mismatch", attempts: 3 }, timeout: 30,
      task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120
    )
  end

  # @spec PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-073
  it "reassesses the authorized publication revision before the expected-head guard" do
    input[:publication_commit_sha] = "b" * 40
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      case activity.name
      when "Activities::CreatePullRequestActivity"
        { pull_request_url: "https://github.com/o/r/pull/9", pull_request_number: 9 }
      when "Activities::ReconcilePartialCloseoutActivity"
        { gaps_remain: false }
      else
        {}
      end
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect(workflow.execute(input)).to include(recovered: true)
    expect(workflow).to have_received(:run_activity).with(
      Activities::AssessSourceClosureActivity,
      hash_including(agent_run_id: 42, source_revision: "b" * 40),
      timeout: 540, schedule_to_close_timeout: 1800,
      retry_policy: described_class::ASSESSMENT_RETRY_POLICY
    )
  end

  # @spec PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-073
  it "replays an assessment command without the selected revision before the reassessment patch" do
    allow(Temporalio::Workflow).to receive(:patched)
      .with("source-closure-recovery-revision-reassessment-v1").and_return(false)
    allow(workflow).to receive(:run_activity).and_return({})

    expect(workflow.send(:assess_source_closure_or_park, 42, true, source_revision: "b" * 40)).to be true
    expect(workflow).to have_received(:run_activity).with(
      Activities::AssessSourceClosureActivity, { agent_run_id: 42, extended_cli_budget: true },
      timeout: 540, schedule_to_close_timeout: 1800,
      retry_policy: described_class::ASSESSMENT_RETRY_POLICY
    )
  end

  # @spec PARTIAL-CLOSEOUT-045
  it "marks the run failed when recovery fails outside assessment" do
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      raise "provision failed" if activity == Activities::ProvisionContainerActivity
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect { workflow.execute(input) }.to raise_error("provision failed")
    expect(workflow).not_to have_received(:run_activity).with(Activities::ParkSourceClosureRecoveryActivity, any_args)
    expect(workflow).to have_received(:run_cleanup_activity).with(
      Activities::MarkAgentRunFailedActivity,
      { agent_run_id: 42, error: "provision failed", failure_type: "RuntimeError" }, timeout: 30
    )
  end

  # @spec PARTIAL-CLOSEOUT-044 PARTIAL-CLOSEOUT-045
  it "parks an assessment whose Temporal activity retries time out" do
    allow(Temporalio::Workflow).to receive(:patched).with("source-closure-recovery-deadline-v1").and_return(true)
    timeout = Temporalio::Error::TimeoutError.new(
      "start to close timeout", type: Temporalio::Error::TimeoutError::TimeoutType::START_TO_CLOSE,
      last_heartbeat_details: []
    )
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      raise activity_error(timeout, retry_state: Temporalio::Error::RetryState::TIMEOUT) if activity == Activities::AssessSourceClosureActivity

      {}
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect(workflow.execute(input)).to include(waiting: true)
    expect(workflow).to have_received(:run_activity).with(
      Activities::ParkSourceClosureRecoveryActivity,
      { agent_run_id: 42, category: "timeout", attempts: 3, auto_retry: true }, timeout: 30,
      task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120
    )
    expect_assessment_activity_deadline
  end

  # @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061
  it "continues the automatic retry chain after an operator recovery epoch parks" do
    input[:operator_authorized] = true
    allow(Temporalio::Workflow).to receive(:patched)
      .with("source-closure-recovery-operator-auto-retry-v1").and_return(true)
    timeout = Temporalio::Error::TimeoutError.new(
      "schedule to close timeout", type: Temporalio::Error::TimeoutError::TimeoutType::SCHEDULE_TO_CLOSE,
      last_heartbeat_details: []
    )
    allow(Temporalio::Workflow).to receive(:patched).with("source-closure-timeout-cause-v1").and_return(true)
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      raise activity_error(timeout, retry_state: Temporalio::Error::RetryState::TIMEOUT) if activity == Activities::AssessSourceClosureActivity

      {}
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect(workflow.execute(input)).to include(waiting: true)
    expect(workflow).to have_received(:run_activity).with(
      Activities::ParkSourceClosureRecoveryActivity,
      { agent_run_id: 42, category: "timeout", attempts: 3, auto_retry: true }, timeout: 30,
      task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120
    )
  end

  # @spec PARTIAL-CLOSEOUT-044 PARTIAL-CLOSEOUT-045
  it "replays assessment parking with its original activity input" do
    allow(Temporalio::Workflow).to receive(:patched).with("source-closure-recovery-auto-retry-v1").and_return(false)
    timeout = Temporalio::Error::TimeoutError.new(
      "start to close timeout", type: Temporalio::Error::TimeoutError::TimeoutType::START_TO_CLOSE,
      last_heartbeat_details: []
    )
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      raise activity_error(timeout, retry_state: Temporalio::Error::RetryState::TIMEOUT) if activity == Activities::AssessSourceClosureActivity

      {}
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect(workflow.execute(input)).to include(waiting: true)
    expect(workflow).to have_received(:run_activity).with(
      Activities::ParkSourceClosureRecoveryActivity,
      { agent_run_id: 42, category: "timeout", attempts: 3 }, timeout: 30,
      task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120
    )
  end

  # @spec PARTIAL-CLOSEOUT-044 TEMPORAL-ORCHESTRATION-017
  it "preserves original park routing when replaying an unpatched recovery history" do
    allow(Temporalio::Workflow).to receive(:patched)
      .with("source-closure-recovery-control-routing-v1").and_return(false)
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      case activity.name
      when "Activities::CreatePullRequestActivity" then { revision_mismatch: true }
      else {}
      end
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect(workflow.execute(input)).to include(waiting: true)
    expect(workflow).to have_received(:run_activity).with(
      Activities::ParkSourceClosureRecoveryActivity,
      { agent_run_id: 42, category: "branch_mismatch", attempts: 3, auto_retry: false }, timeout: 30
    )
  end

  # SDK boundary: this exercises BaseWorkflow's actual execute_activity call,
  # rather than only mocking the workflow wrapper.
  # @spec PARTIAL-CLOSEOUT-044 TEMPORAL-ORCHESTRATION-017
  it "uses the bounded control command when parking a recovery" do
    allow(Temporalio::Workflow).to receive(:patched)
      .with("source-closure-recovery-control-routing-v1").and_return(true)
    allow(Temporalio::Workflow).to receive(:execute_activity).and_return({})

    workflow.send(:park_source_closure_recovery,
      agent_run_id: 42, category: "timeout", attempts: 3, auto_retry: true)

    expect(Temporalio::Workflow).to have_received(:execute_activity).with(
      Activities::ParkSourceClosureRecoveryActivity,
      { agent_run_id: 42, category: "timeout", attempts: 3, auto_retry: true },
      start_to_close_timeout: 30,
      retry_policy: Workflows::BaseWorkflow::DEFAULT_RETRY_POLICY,
      task_queue: Paid::POLL_TASK_QUEUE,
      schedule_to_close_timeout: 120
    )
  end

  # @spec PARTIAL-CLOSEOUT-044 PARTIAL-CLOSEOUT-045
  it "parks start-to-close timeouts that exhaust the maximum attempt count" do
    timeout = Temporalio::Error::TimeoutError.new(
      "start to close timeout", type: Temporalio::Error::TimeoutError::TimeoutType::START_TO_CLOSE,
      last_heartbeat_details: []
    )
    allow(Temporalio::Workflow).to receive(:patched).with("source-closure-timeout-cause-v1").and_return(true)
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      raise activity_error(timeout, retry_state: Temporalio::Error::RetryState::MAXIMUM_ATTEMPTS_REACHED) if activity == Activities::AssessSourceClosureActivity

      {}
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect(workflow.execute(input)).to include(waiting: true)
    expect(workflow).to have_received(:run_activity).with(
      Activities::ParkSourceClosureRecoveryActivity,
      { agent_run_id: 42, category: "timeout", attempts: 3, auto_retry: true }, timeout: 30,
      task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120
    )
    expect(workflow).not_to have_received(:run_cleanup_activity).with(Activities::MarkAgentRunFailedActivity, anything, timeout: 30)
  end

  # @spec PARTIAL-CLOSEOUT-044 PARTIAL-CLOSEOUT-045
  it "preserves the terminal command path when replaying before the timeout-cause patch" do
    timeout = Temporalio::Error::TimeoutError.new(
      "start to close timeout", type: Temporalio::Error::TimeoutError::TimeoutType::START_TO_CLOSE,
      last_heartbeat_details: []
    )
    allow(Temporalio::Workflow).to receive(:patched).with("source-closure-timeout-cause-v1").and_return(false)
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      raise activity_error(timeout, retry_state: Temporalio::Error::RetryState::MAXIMUM_ATTEMPTS_REACHED) if activity == Activities::AssessSourceClosureActivity

      {}
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ActivityError)
    expect(workflow).to have_received(:run_cleanup_activity).with(Activities::MarkAgentRunFailedActivity, anything, timeout: 30)
  end

  # @spec PARTIAL-CLOSEOUT-044 PARTIAL-CLOSEOUT-045
  it "keeps the pushed branch waiting when unsuccessful responses exhaust recovery retries" do
    allow(Temporalio::Workflow).to receive(:patched)
      .with("source-closure-retry-unsuccessful-response-v1").and_return(true)
    failure = Temporalio::Error::ApplicationError.new(
      "transport returned an unsuccessful response", { "category" => "unsuccessful_response" },
      type: "SourceClosureAssessmentFailure"
    )
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      raise activity_error(failure, retry_state: Temporalio::Error::RetryState::MAXIMUM_ATTEMPTS_REACHED) if activity == Activities::AssessSourceClosureActivity

      {}
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect(workflow.execute(input)).to include(waiting: true)
    expect(workflow).to have_received(:run_activity).with(
      Activities::ParkSourceClosureRecoveryActivity,
      { agent_run_id: 42, category: "unsuccessful_response", attempts: 3, auto_retry: true }, timeout: 30,
      task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120
    )
    expect(workflow).not_to have_received(:run_activity).with(Activities::CreatePullRequestActivity, any_args)
  end

  # @spec PARTIAL-CLOSEOUT-044 PARTIAL-CLOSEOUT-045
  it "replays an existing unsuccessful response through the original failure path" do
    allow(Temporalio::Workflow).to receive(:patched)
      .with("source-closure-retry-unsuccessful-response-v1").and_return(false)
    failure = Temporalio::Error::ApplicationError.new(
      "transport returned an unsuccessful response", { "category" => "unsuccessful_response" },
      type: "SourceClosureAssessmentFailure"
    )
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      raise activity_error(failure, retry_state: Temporalio::Error::RetryState::MAXIMUM_ATTEMPTS_REACHED) if activity == Activities::AssessSourceClosureActivity

      {}
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ActivityError)
    expect(workflow).not_to have_received(:run_activity).with(Activities::ParkSourceClosureRecoveryActivity, any_args)
    expect(workflow).to have_received(:run_cleanup_activity).with(
      Activities::MarkAgentRunFailedActivity, anything, timeout: 30
    )
  end

  # @spec PARTIAL-CLOSEOUT-045
  it "terminally fails a non-recoverable assessment without leaving the run waiting" do
    authentication_error = Temporalio::Error::ApplicationError.new(
      "credentials unavailable", { "category" => "authentication_unavailable" },
      type: "SourceClosureAssessmentFailure", non_retryable: true
    )
    allow(workflow).to receive(:run_activity) do |activity, _input, **_options|
      raise activity_error(authentication_error) if activity == Activities::AssessSourceClosureActivity

      {}
    end
    allow(workflow).to receive(:run_cleanup_activity)

    expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ActivityError)
    expect(workflow).to have_received(:run_cleanup_activity).with(
      Activities::MarkAgentRunFailedActivity,
      { agent_run_id: 42, error: "credentials unavailable", failure_type: "SourceClosureAssessmentFailure" }, timeout: 30
    )
  end
end
