# frozen_string_literal: true

require "rails_helper"

RSpec.describe Workflows::AgentExecutionWorkflow do # @spec TEMPORAL-ORCHESTRATION-003
  let(:workflow) { described_class.new }
  let(:thread_version) { "sha256:#{"a" * 64}" }

  before do
    allow(Temporalio::Workflow).to receive(:deprecate_patch)
  end

  describe "class" do
    it "inherits from BaseWorkflow" do
      expect(described_class.superclass).to eq(Workflows::BaseWorkflow)
    end

    it "is a Temporal workflow definition" do
      expect(described_class).to be < Temporalio::Workflow::Definition
    end
  end

  describe "#execute" do
    it "accepts a single input parameter" do
      params = workflow.method(:execute).parameters
      expect(params).to eq([ [ :req, :input ] ])
    end
  end

  describe "NO_RETRY" do
    it "defines a no-retry policy with max_attempts of 1" do
      policy = described_class::NO_RETRY
      expect(policy).to be_a(Temporalio::RetryPolicy)
      expect(policy.max_attempts).to eq(1)
    end
  end

  describe "CLEANUP_RETRY_POLICY" do
    it "defines a retry policy with 5 attempts and backoff" do
      policy = described_class::CLEANUP_RETRY_POLICY
      expect(policy).to be_a(Temporalio::RetryPolicy)
      expect(policy.max_attempts).to eq(5)
      expect(policy.initial_interval).to eq(2)
      expect(policy.backoff_coefficient).to eq(2)
    end
  end

  describe "source-closure assessment recovery" do
    before do
      allow(Temporalio::Workflow).to receive(:patched).and_return(true)
    end

    # @spec PARTIAL-CLOSEOUT-044
    it "preserves the original assessment command before the CLI budget patch" do
      allow(Temporalio::Workflow).to receive(:patched).with("source-closure-cli-budget-v1").and_return(false)
      allow(workflow).to receive(:run_activity).and_return({})

      expect(workflow.send(:assess_source_closure_or_park, 42)).to eq(waiting: false)
      expect(workflow).to have_received(:run_activity).with(
        Activities::AssessSourceClosureActivity, { agent_run_id: 42 }, timeout: 120,
        retry_policy: described_class::SOURCE_CLOSURE_RETRY_POLICY
      )
    end

    def source_closure_activity_error(cause, retry_state:)
      begin
        begin
          raise cause
        rescue
          raise Temporalio::Error::ActivityError.new(
            "activity failed", scheduled_event_id: 1, started_event_id: 2, identity: "worker-1",
            activity_type: "AssessSourceClosure", activity_id: "assessment-1",
            retry_state: retry_state
          )
        end
      rescue => error
        error
      end
    end

    def unsuccessful_source_closure_error
      failure = Temporalio::Error::ApplicationError.new(
        "transport returned an unsuccessful response", { "category" => "unsuccessful_response" },
        type: "SourceClosureAssessmentFailure"
      )
      source_closure_activity_error(failure,
        retry_state: Temporalio::Error::RetryState::MAXIMUM_ATTEMPTS_REACHED)
    end

    # @spec PARTIAL-CLOSEOUT-044
    it "parks an assessment whose Temporal activity retries time out" do
      timeout = Temporalio::Error::TimeoutError.new(
        "start to close timeout", type: Temporalio::Error::TimeoutError::TimeoutType::START_TO_CLOSE,
        last_heartbeat_details: []
      )
      error = source_closure_activity_error(timeout, retry_state: Temporalio::Error::RetryState::TIMEOUT)
      allow(workflow).to receive(:run_activity).and_raise(error)
      allow(workflow).to receive(:run_activity)
        .with(Activities::ParkSourceClosureRecoveryActivity, anything, timeout: 30,
          task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120)
        .and_return({})

      expect(workflow.send(:assess_source_closure_or_park, 42)).to eq(waiting: true)
      expect(workflow).to have_received(:run_activity).with(
        Activities::ParkSourceClosureRecoveryActivity,
        { agent_run_id: 42, category: "timeout", attempts: 3 }, timeout: 30,
        task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120
      )
    end

    # @spec PARTIAL-CLOSEOUT-044 TEMPORAL-ORCHESTRATION-017
    it "keeps long assessment work on its queue while parking on bounded control capacity" do
      timeout = Temporalio::Error::TimeoutError.new(
        "start to close timeout", type: Temporalio::Error::TimeoutError::TimeoutType::START_TO_CLOSE,
        last_heartbeat_details: []
      )
      error = source_closure_activity_error(timeout, retry_state: Temporalio::Error::RetryState::TIMEOUT)
      allow(Temporalio::Workflow).to receive(:patched)
        .with("source-closure-recovery-control-routing-v1").and_return(true)
      allow(workflow).to receive(:run_activity).and_raise(error)
      allow(workflow).to receive(:run_activity)
        .with(Activities::ParkSourceClosureRecoveryActivity, anything,
          timeout: 30, task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120).and_return({})

      workflow.send(:assess_source_closure_or_park, 42)

      expect(workflow).to have_received(:run_activity).with(Activities::AssessSourceClosureActivity,
        { agent_run_id: 42, extended_cli_budget: true }, timeout: 540,
        schedule_to_close_timeout: 1800, retry_policy: described_class::SOURCE_CLOSURE_RETRY_POLICY)
    end

    # @spec PARTIAL-CLOSEOUT-044 TEMPORAL-ORCHESTRATION-017
    it "preserves legacy park routing and bounds for an unpatched history" do
      timeout = Temporalio::Error::TimeoutError.new(
        "start to close timeout", type: Temporalio::Error::TimeoutError::TimeoutType::START_TO_CLOSE,
        last_heartbeat_details: []
      )
      error = source_closure_activity_error(timeout, retry_state: Temporalio::Error::RetryState::TIMEOUT)
      allow(Temporalio::Workflow).to receive(:patched)
        .with("source-closure-recovery-control-routing-v1").and_return(false)
      allow(workflow).to receive(:run_activity).and_raise(error)
      allow(workflow).to receive(:run_activity)
        .with(Activities::ParkSourceClosureRecoveryActivity, anything, timeout: 30).and_return({})

      workflow.send(:assess_source_closure_or_park, 42)

      expect(workflow).to have_received(:run_activity).with(Activities::ParkSourceClosureRecoveryActivity,
        { agent_run_id: 42, category: "timeout", attempts: 3 }, timeout: 30)
    end

    # @spec PARTIAL-CLOSEOUT-044
    it "parks start-to-close timeouts after maximum attempts on the current history path" do
      timeout = Temporalio::Error::TimeoutError.new(
        "start to close timeout", type: Temporalio::Error::TimeoutError::TimeoutType::START_TO_CLOSE,
        last_heartbeat_details: []
      )
      error = source_closure_activity_error(timeout, retry_state: Temporalio::Error::RetryState::MAXIMUM_ATTEMPTS_REACHED)
      allow(Temporalio::Workflow).to receive(:patched).with("source-closure-timeout-cause-v1").and_return(true)
      allow(workflow).to receive(:run_activity).and_raise(error)
      allow(workflow).to receive(:run_activity)
        .with(Activities::ParkSourceClosureRecoveryActivity, anything, timeout: 30,
          task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120).and_return({})

      expect(workflow.send(:assess_source_closure_or_park, 42)).to eq(waiting: true)
      expect(workflow).to have_received(:run_activity).with(
        Activities::ParkSourceClosureRecoveryActivity,
        { agent_run_id: 42, category: "timeout", attempts: 3 }, timeout: 30,
        task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120
      )
    end

    # @spec PARTIAL-CLOSEOUT-044
    it "retains the unpatched primary timeout command path for old histories" do
      timeout = Temporalio::Error::TimeoutError.new(
        "start to close timeout", type: Temporalio::Error::TimeoutError::TimeoutType::START_TO_CLOSE,
        last_heartbeat_details: []
      )
      error = source_closure_activity_error(timeout, retry_state: Temporalio::Error::RetryState::MAXIMUM_ATTEMPTS_REACHED)
      allow(Temporalio::Workflow).to receive(:patched).with("source-closure-timeout-cause-v1").and_return(false)
      allow(workflow).to receive(:run_activity).and_raise(error)

      expect { workflow.send(:assess_source_closure_or_park, 42) }.to raise_error(Temporalio::Error::ActivityError)
      expect(workflow).not_to have_received(:run_activity).with(Activities::ParkSourceClosureRecoveryActivity, anything, timeout: 30)
    end

    # @spec PARTIAL-CLOSEOUT-044
    it "parks a pushed branch when unsuccessful assessment responses exhaust retries" do
      allow(Temporalio::Workflow).to receive(:patched)
        .with("source-closure-unsuccessful-response-recovery-v1").and_return(true)
      allow(workflow).to receive(:run_activity).and_raise(unsuccessful_source_closure_error)
      allow(workflow).to receive(:run_activity)
        .with(Activities::ParkSourceClosureRecoveryActivity, anything, timeout: 30,
          task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120)
        .and_return({})

      expect(workflow.send(:assess_source_closure_or_park, 42)).to eq(waiting: true)
      expect(workflow).to have_received(:run_activity).with(
        Activities::ParkSourceClosureRecoveryActivity,
        { agent_run_id: 42, category: "unsuccessful_response", attempts: 3 }, timeout: 30,
        task_queue: Paid::POLL_TASK_QUEUE, schedule_to_close_timeout: 120
      )
    end

    # @spec PARTIAL-CLOSEOUT-044
    it "replays an existing unsuccessful response without changing its failure path" do
      error = unsuccessful_source_closure_error
      allow(Temporalio::Workflow).to receive(:patched)
        .with("source-closure-unsuccessful-response-recovery-v1").and_return(false)
      allow(workflow).to receive(:run_activity).and_raise(error)

      expect { workflow.send(:assess_source_closure_or_park, 42) }.to raise_error(error)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ParkSourceClosureRecoveryActivity, any_args)
    end
  end

  describe "create_issue fallback" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "create_issue" } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(600)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    def stub_issue_activities(issue_created:)
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: true }
        when "Activities::CompleteIssueGoalActivity"
          { agent_run_id: 42, success: true, issue_created: issue_created }
        when "Activities::CreateGithubIssueActivity"
          { agent_run_id: 42, issue_url: "https://github.com/o/r/issues/1", issue_number: 1 }
        else {}
        end
      end
    end

    def stub_multi_issue_plan_activities
      multi_plan = {
        tasks: [ { index: 0, title: "Task A", body: "Body", dependencies: [] } ],
        parent_issue_number: 10,
        plan_revision: "multi-issue-plan-revision"
      }
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: true }
        when "Activities::CompleteIssueGoalActivity"
          { agent_run_id: 42, success: true, issue_created: false }
        when "Activities::ParseCrossRepoIssuePlanActivity" then { plan: nil }
        when "Activities::ParseMultiIssuePlanActivity" then { plan: multi_plan }
        when "Activities::CreateMultipleIssuesActivity"
          { agent_run_id: 42, created_issues: [ { github_number: 101 } ], parent_issue_updated: true }
        else {}
        end
      end
    end

    def stub_no_multi_issue_plan_activities
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: true }
        when "Activities::CompleteIssueGoalActivity"
          { agent_run_id: 42, success: true, issue_created: false }
        when "Activities::ParseCrossRepoIssuePlanActivity" then { plan: nil }
        when "Activities::ParseMultiIssuePlanActivity" then { plan: nil }
        when "Activities::CreateGithubIssueActivity"
          { agent_run_id: 42, issue_url: "https://github.com/o/r/issues/1", issue_number: 1 }
        else {}
        end
      end
    end

    def stub_issue_creation_rejected
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: true }
        when "Activities::CompleteIssueGoalActivity"
          { agent_run_id: 42, success: true, issue_created: false }
        when "Activities::CreateGithubIssueActivity"
          raise Temporalio::Error::ApplicationError.new(
            "Agent already attempted and failed to create the GitHub issue; refusing fallback issue creation",
            type: "IssueDraftInvalid",
            non_retryable: true
          )
        when "Activities::MarkAgentRunFailedActivity",
          "Activities::CleanupContainerActivity",
          "Activities::CleanupServicesActivity",
          "Activities::CleanupWorktreeActivity",
          "Activities::EnqueueJanitorActivity"
          {}
        else {}
        end
      end
    end

    it "runs CreateGithubIssueActivity when CompleteIssueGoalActivity returns issue_created: false" do
      stub_issue_activities(issue_created: false)

      result = workflow.execute(input)

      expect(result[:success]).to be true
      expect(workflow).to have_received(:run_activity)
        .with(Activities::CreateGithubIssueActivity, { agent_run_id: 42 },
              timeout: 120, retry_policy: described_class::NO_RETRY)
    end

    it "skips CreateGithubIssueActivity when CompleteIssueGoalActivity returns issue_created: true" do
      stub_issue_activities(issue_created: true)

      result = workflow.execute(input)

      expect(result[:success]).to be true
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CreateGithubIssueActivity, anything,
              timeout: anything, retry_policy: anything)
    end

    it "skips fallback issue creation when CompleteIssueGoalActivity reports a finished run" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: true }
        when "Activities::CompleteIssueGoalActivity"
          { agent_run_id: 42, success: false, issue_created: false, skipped: true, finished: true, cancelled: true }
        else {}
        end
      end

      result = workflow.execute(input)

      expect(result[:success]).to be true
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ParseCrossRepoIssuePlanActivity, anything,
          timeout: anything, retry_policy: anything)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CreateGithubIssueActivity, anything,
          timeout: anything, retry_policy: anything)
    end

    it "marks the run failed when fallback issue creation is rejected" do
      stub_issue_creation_rejected

      expect {
        workflow.execute(input)
      }.to raise_error(Temporalio::Error::ApplicationError)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::MarkAgentRunFailedActivity,
          hash_including(agent_run_id: 42,
            error: "Agent already attempted and failed to create the GitHub issue; refusing fallback issue creation"),
          timeout: 30, task_queue: Paid.poll_task_queue, schedule_to_close_timeout: 120)
    end

    it "runs CreateMultipleIssuesActivity with the parsed plan revision when a multi-issue plan is detected" do # @spec ISSUE-TREE-003
      stub_multi_issue_plan_activities

      result = workflow.execute(input)

      expect(result[:success]).to be true
      expect(workflow).to have_received(:run_activity)
        .with(Activities::CreateMultipleIssuesActivity,
          hash_including(agent_run_id: 42, tasks: anything, parent_issue_number: 10,
            plan_revision: "multi-issue-plan-revision"),
          timeout: 300, retry_policy: described_class::NO_RETRY)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CreateGithubIssueActivity, anything,
          timeout: anything, retry_policy: anything)
    end

    it "falls back to single-issue creation when no multi-issue plan is detected" do
      stub_no_multi_issue_plan_activities

      result = workflow.execute(input)

      expect(result[:success]).to be true
      expect(workflow).to have_received(:run_activity)
        .with(Activities::CreateGithubIssueActivity, { agent_run_id: 42 },
          timeout: 120, retry_policy: described_class::NO_RETRY)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CreateMultipleIssuesActivity, anything,
          timeout: anything, retry_policy: anything)
    end
  end

  describe "activity timeout for create_issue goal" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "create_issue" } }

    before do
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    it "uses shorter start_to_close_timeout for create_issue goals" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 3, agent_timeout_seconds: AGENT_TIMEOUT_DEFAULT, issue_goal_timeout_seconds: Activities::RunAgentActivity::DEFAULT_ISSUE_GOAL_TIMEOUT }
        when "Activities::RunAgentActivity"
          expected_timeout = (Activities::RunAgentActivity::DEFAULT_ISSUE_GOAL_TIMEOUT * 3) + 300
          expect(opts[:start_to_close_timeout]).to eq(expected_timeout)
          { success: true }
        when "Activities::CompleteIssueGoalActivity"
          { agent_run_id: 42, success: true, issue_created: true }
        else {}
        end
      end

      workflow.execute(input)
    end

    it "falls back to defaults when CreateAgentRunActivity omits timeout keys (replay compatibility)" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity"
          expected_timeout = (Activities::RunAgentActivity::DEFAULT_ISSUE_GOAL_TIMEOUT * 1) + 300
          expect(opts[:start_to_close_timeout]).to eq(expected_timeout)
          { success: true }
        when "Activities::CompleteIssueGoalActivity"
          { agent_run_id: 42, success: true, issue_created: true }
        else {}
        end
      end

      workflow.execute(input)
    end
  end

  describe "analyze_issue goal" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "analyze_issue" } }

    before do
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    def expect_analyze_issue_followup(goal:)
      expect(workflow).to have_received(:run_activity)
        .with(Activities::CreateFollowupRunActivity, { agent_run_id: 42, goal: goal },
          timeout: 30)
    end

    it "runs AnalyzeIssueActivity and queues a create_pr follow-up when context is sufficient" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::AnalyzeIssueActivity"
          { agent_run_id: 42, sufficient_context: true }
        when "Activities::CreateFollowupRunActivity"
          { agent_run_id: 42, followup_agent_run_id: 43, goal: "create_pr" }
        else {}
        end
      end

      result = workflow.execute(input)

      expect(result).to eq(success: true, agent_run_id: 42, sufficient_context: true)
      expect(workflow).to have_received(:run_activity)
        .with(Activities::AnalyzeIssueActivity, { agent_run_id: 42 },
          start_to_close_timeout: anything, retry_policy: described_class::NO_RETRY)
      expect_analyze_issue_followup(goal: "create_pr")
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ProvisionContainerActivity, anything, any_args)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::RunAgentActivity, anything, any_args)
    end

    # @spec ISSUE-ANALYSIS-019 LLM-ROUTING-005 PARTIAL-CLOSEOUT-049
    it "routes an acceptance audit through its isolated-text activity without a coding container or clone" do
      audit_input = input.merge(continuation_mode: "acceptance_audit")
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAcceptanceAuditActivity" then { agent_run_id: 42, assessment_recorded: true }
        else {}
        end
      end

      result = workflow.execute(audit_input)

      expect(result).to eq(success: true, agent_run_id: 42, acceptance_audit: true)
      expect(workflow).to have_received(:run_activity)
        .with(Activities::RunAcceptanceAuditActivity, { agent_run_id: 42 },
          start_to_close_timeout: anything, retry_policy: described_class::NO_RETRY)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ProvisionContainerActivity, anything, any_args)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CloneRepoActivity, anything, any_args)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::RunAgentActivity, anything, any_args)
    end

    it "queues an enhance_issue follow-up when context is insufficient" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::AnalyzeIssueActivity"
          { agent_run_id: 42, sufficient_context: false }
        when "Activities::CreateFollowupRunActivity"
          { agent_run_id: 42, followup_agent_run_id: 43, goal: "enhance_issue" }
        else {}
        end
      end

      workflow.execute(input)

      expect_analyze_issue_followup(goal: "enhance_issue")
    end

    it "uses the issue-goal timeout for AnalyzeIssueActivity" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity"
          {
            agent_run_id: 42,
            issue_goal_timeout_seconds: 180
          }
        when "Activities::AnalyzeIssueActivity"
          expect(opts[:start_to_close_timeout]).to eq(180)
          { agent_run_id: 42, sufficient_context: true }
        when "Activities::CreateFollowupRunActivity"
          { agent_run_id: 42, followup_agent_run_id: 43, goal: "create_pr" }
        else {}
        end
      end

      workflow.execute(input)
    end

    it "fails loudly when AnalyzeIssueActivity returns an invalid payload" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::AnalyzeIssueActivity" then {}
        when "Activities::MarkAgentRunFailedActivity",
          "Activities::CleanupContainerActivity",
          "Activities::CleanupServicesActivity",
          "Activities::CleanupWorktreeActivity",
          "Activities::EnqueueJanitorActivity"
          {}
        else {}
        end
      end

      expect {
        workflow.execute(input)
      }.to raise_error(Temporalio::Error::ApplicationError, /AnalyzeIssueActivity returned an invalid result payload/)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CreateFollowupRunActivity, anything, any_args)
    end

    # @spec ISSUE-ANALYSIS-018
    it "preserves an unexpected analysis error's type and detail for failure handling" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::AnalyzeIssueActivity"
          raise Temporalio::Error::ApplicationError.new(
            "wrong number of arguments (given 0, expected 1)", type: "ArgumentError", non_retryable: true
          )
        else {}
        end
      end

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ApplicationError,
        "wrong number of arguments (given 0, expected 1)")

      expect(workflow).to have_received(:run_activity)
        .with(Activities::MarkAgentRunFailedActivity,
          hash_including(
            agent_run_id: 42,
            error: "wrong number of arguments (given 0, expected 1)",
            failure_type: "ArgumentError"
          ),
          timeout: 30, task_queue: Paid.poll_task_queue, schedule_to_close_timeout: 120)
    end
  end

  describe "enhance_issue goal" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "enhance_issue" } }

    before do
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
      allow(workflow).to receive(:run_activity) do |klass, _input, **_opts|
        case klass.name
        when "Activities::CreateAgentRunActivity"
          { agent_run_id: 42, focus: "general", runner_attempt_count: 1,
            agent_timeout_seconds: 3600, issue_goal_timeout_seconds: 600 }
        when "Activities::RunAgentActivity"
          { agent_run_id: 42, success: true, has_changes: false }
        when "Activities::EnhanceIssueActivity" then { agent_run_id: 42, success: true }
        else {}
        end
      end
    end

    it "runs EnhanceIssueActivity in post-run mode after container provisioning" do
      result = workflow.execute(input)
      expect(result).to eq(success: true, agent_run_id: 42)
      expect(workflow).to have_received(:run_activity)
        .with(Activities::EnhanceIssueActivity, { agent_run_id: 42, post_run: true },
          start_to_close_timeout: 300, retry_policy: described_class::NO_RETRY)
      expect(workflow).to have_received(:run_activity)
        .with(Activities::ProvisionContainerActivity, anything, any_args)
      expect(workflow).to have_received(:run_activity)
        .with(Activities::RunAgentActivity, anything, any_args)
    end

    it "propagates sufficient_context from EnhanceIssueActivity into the workflow result" do
      allow(workflow).to receive(:run_activity) do |klass, _input, **_opts|
        case klass.name
        when "Activities::CreateAgentRunActivity"
          { agent_run_id: 42, focus: "general", runner_attempt_count: 1,
            agent_timeout_seconds: 3600, issue_goal_timeout_seconds: 600 }
        when "Activities::RunAgentActivity"
          { agent_run_id: 42, success: true, has_changes: false }
        when "Activities::EnhanceIssueActivity"
          { agent_run_id: 42, success: true, sufficient_context: true }
        else {}
        end
      end

      result = workflow.execute(input)
      expect(result).to eq(success: true, agent_run_id: 42, sufficient_context: true)
    end

    # @spec ISSUE-ENHANCEMENT-014
    # When EnhanceIssueActivity concludes sufficient_context: true, the
    # workflow queues a create_pr follow-up so the analyze->enhance loop
    # converges instead of leaving the issue in the non-eligible `completed`
    # paid_state forever (#3842).
    it "queues a create_pr follow-up when enhancement concludes sufficient_context: true" do
      allow(workflow).to receive(:run_activity) do |klass, _input, **_opts|
        case klass.name
        when "Activities::CreateAgentRunActivity"
          { agent_run_id: 42, focus: "general", runner_attempt_count: 1,
            agent_timeout_seconds: 3600, issue_goal_timeout_seconds: 600 }
        when "Activities::RunAgentActivity"
          { agent_run_id: 42, success: true, has_changes: false }
        when "Activities::EnhanceIssueActivity"
          { agent_run_id: 42, success: true, sufficient_context: true }
        when "Activities::CreateFollowupRunActivity"
          { agent_run_id: 42, followup_agent_run_id: 43, goal: "create_pr" }
        else {}
        end
      end

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::CreateFollowupRunActivity, { agent_run_id: 42, goal: "create_pr" },
          timeout: 30)
    end

    # @spec ISSUE-ENHANCEMENT-014
    # When enhancement concludes sufficient_context: false (a clarifying-questions
    # comment was posted), no follow-up should be queued — the issue needs human
    # input before it can move to create_pr.
    it "does not queue a create_pr follow-up when enhancement concludes insufficient" do
      allow(workflow).to receive(:run_activity) do |klass, _input, **_opts|
        case klass.name
        when "Activities::CreateAgentRunActivity"
          { agent_run_id: 42, focus: "general", runner_attempt_count: 1,
            agent_timeout_seconds: 3600, issue_goal_timeout_seconds: 600 }
        when "Activities::RunAgentActivity"
          { agent_run_id: 42, success: true, has_changes: false }
        when "Activities::EnhanceIssueActivity"
          { agent_run_id: 42, success: true, sufficient_context: false }
        else {}
        end
      end

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CreateFollowupRunActivity, anything, any_args)
    end
  end

  describe "layered-verification audit goal" do
    let(:input) { { project_id: 1, goal: "layered_verification_audit" } }

    before do
      allow(Temporalio::Workflow).to receive_messages(
        logger: Rails.logger, patched: true, now: Time.zone.at(100)
      )
      allow(workflow).to receive(:run_activity) do |klass, _input, **_opts|
        case klass.name
        when "Activities::CreateAgentRunActivity"
          { agent_run_id: 42, focus: "general", runner_attempt_count: 1,
            agent_timeout_seconds: 3600, issue_goal_timeout_seconds: 600,
            audit_timeout_seconds: 60 }
        when "Activities::RunAgentActivity"
          { agent_run_id: 42, success: true, has_changes: false }
        when "Activities::RecordLayeredVerificationResultsActivity"
          { agent_run_id: 42, check_result_count: 1 }
        when "Activities::CompleteLayeredVerificationAuditActivity"
          { agent_run_id: 42, success: true, coverage: {} }
        else {}
        end
      end
    end

    # @spec LAYERED-VERIFY-010 LAYERED-VERIFY-024
    it "synthesizes coverage and completes without entering issue or pull-request handling" do
      result = workflow.execute(input)

      expect(result).to eq(success: true, agent_run_id: 42, coverage: {})
      expect(workflow).to have_received(:run_activity).with(Activities::RunAgentActivity,
        { agent_run_id: 42 }, hash_including(start_to_close_timeout: 60, schedule_to_close_timeout: 60)).ordered
      expect(workflow).to have_received(:run_activity).with(Activities::RunLayeredVerificationChecksActivity,
        { agent_run_id: 42 }, timeout: 60, retry_policy: described_class::NO_RETRY).ordered
      expect(workflow).to have_received(:run_activity).with(Activities::RecordLayeredVerificationResultsActivity,
        { agent_run_id: 42 }, timeout: 30, retry_policy: described_class::NO_RETRY).ordered
      expect(workflow).to have_received(:run_activity).with(Activities::CompleteLayeredVerificationAuditActivity,
        { agent_run_id: 42 }, timeout: 30, retry_policy: described_class::NO_RETRY).ordered
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::MarkAgentRunCompleteActivity, anything, any_args)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CreatePullRequestActivity, anything, any_args)
    end

    # @spec LAYERED-VERIFY-024 TEMPORAL-ORCHESTRATION-015
    it "records partial audit evidence before preserving the original agent failure" do
      allow(workflow).to receive(:run_activity).with(Activities::RunAgentActivity, anything, any_args)
        .and_raise("audit timed out")

      expect { workflow.execute(input) }.to raise_error(RuntimeError, "audit timed out")

      expect(workflow).to have_received(:run_activity).with(Activities::RecordLayeredVerificationResultsActivity,
        { agent_run_id: 42 }, timeout: 30, retry_policy: described_class::NO_RETRY).ordered
      expect(workflow).to have_received(:run_activity).with(Activities::MarkAgentRunFailedActivity,
        hash_including(agent_run_id: 42, error: "audit timed out"),
        timeout: 30, schedule_to_close_timeout: 120, task_queue: Paid.poll_task_queue).ordered
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CompleteLayeredVerificationAuditActivity, anything, any_args)
    end

    # @spec LAYERED-VERIFY-024
    it "preserves the agent failure when recording its partial evidence also fails" do
      allow(workflow).to receive(:run_activity).with(Activities::RunAgentActivity, anything, any_args)
        .and_raise("audit timed out")
      allow(workflow).to receive(:run_activity).with(Activities::RecordLayeredVerificationResultsActivity, anything, any_args)
        .and_raise("recording failed")

      expect { workflow.execute(input) }.to raise_error(RuntimeError, "audit timed out")

      expect(workflow).to have_received(:run_activity)
        .with(Activities::RecordLayeredVerificationResultsActivity, anything, any_args)
    end

    # @spec LAYERED-VERIFY-024
    it "honors cancellation while retaining partial results" do
      allow(workflow).to receive(:run_activity).with(Activities::RunAgentActivity, anything, any_args)
        .and_raise("audit timed out")
      allow(workflow).to receive(:run_activity).with(Activities::RecordLayeredVerificationResultsActivity, anything, any_args)
        .and_raise(Temporalio::Error::CanceledError.new("cancelled"))

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::CanceledError)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::MarkAgentRunFailedActivity, anything, any_args)
    end

    # @spec LAYERED-VERIFY-024
    it "retains the prior failure history when partial recording is not patched" do
      allow(Temporalio::Workflow).to receive(:patched).with("layered-verification-partial-outcomes-v1").and_return(false)
      allow(workflow).to receive(:run_activity).with(Activities::RunAgentActivity, anything, any_args)
        .and_raise("audit timed out")

      expect { workflow.execute(input) }.to raise_error(RuntimeError, "audit timed out")

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::RecordLayeredVerificationResultsActivity, anything, any_args)
    end

    # @spec LAYERED-VERIFY-024
    it "gives formal checks only the audit budget remaining after the agent" do
      allow(Temporalio::Workflow).to receive(:now).and_return(Time.zone.at(100), Time.zone.at(145))

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity).with(Activities::RunLayeredVerificationChecksActivity,
        { agent_run_id: 42 }, timeout: 15, retry_policy: described_class::NO_RETRY)
    end
  end

  describe "quality gate" do
    let(:input) { { project_id: 1, issue_id: 1 } }

    before do
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::CheckQualityGateActivity"
          { allowed: false, reason: "quality_gate_breached", breaches: [ { metric: "composite_score" } ] }
        when "Activities::MarkAgentRunFailedActivity",
          "Activities::CleanupMcpServersActivity",
          "Activities::CleanupContainerActivity",
          "Activities::CleanupServicesActivity",
          "Activities::CleanupWorktreeActivity",
          "Activities::EnqueueJanitorActivity"
          {}
        else
          raise "unexpected activity #{activity_class.name}"
        end
      end
    end

    it "stops before provisioning when the gate is blocked" do
      result = workflow.execute(input)

      expect(result).to eq(success: false, quality_gate_blocked: true, agent_run_id: 42)
      expect(workflow).to have_received(:run_activity)
        .with(Activities::MarkAgentRunFailedActivity,
          { agent_run_id: 42, error: "Quality gate blocked this run: composite_score" },
          timeout: 30, task_queue: Paid.poll_task_queue, schedule_to_close_timeout: 120)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ProvisionContainerActivity, anything, any_args)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::RunAgentActivity, anything, any_args)
    end

    it "does not synthesize a requested agent type for direct workflows" do
      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::CreateAgentRunActivity, hash_excluding(:agent_type), timeout: 30)
    end
  end

  describe "review goal" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "review", source_pull_request_number: 42 } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    def stub_review_activities
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: true }
        when "Activities::CompleteReviewGoalActivity" then { agent_run_id: 42, success: true }
        else {}
        end
      end
    end

    # @spec CONTAINER-RUNTIME-073
    it "carries selected placement into child creation and provisioning" do
      stub_review_activities

      workflow.execute(input.merge(container_host: "remote"))

      expect(workflow).to have_received(:run_activity).with(
        Activities::CreateAgentRunActivity, hash_including(container_host: "remote"), timeout: 30
      )
      expect(workflow).to have_received(:run_activity).with(
        Activities::ProvisionContainerActivity, hash_including(container_host: "remote"), any_args
      )
    end

    it "runs CompleteReviewGoalActivity after a successful agent run" do
      stub_review_activities

      result = workflow.execute(input)

      expect(result[:success]).to be true
      expect(workflow).to have_received(:run_activity)
        .with(Activities::CompleteReviewGoalActivity, { agent_run_id: 42 },
              timeout: 30, retry_policy: described_class::NO_RETRY)
    end

    it "does not run PR creation or push activities" do
      stub_review_activities

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CreatePullRequestActivity, anything, timeout: anything)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::PushBranchActivity, anything, timeout: anything)
    end

    it "does not run PreparePrPromptActivity for review goals" do
      stub_review_activities

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::PreparePrPromptActivity, anything, timeout: anything)
    end

    it "does not run RebaseBranchActivity for review goals" do
      stub_review_activities

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::RebaseBranchActivity, anything, timeout: anything)
    end
  end

  describe "maintenance goal" do
    let(:input) { { project_id: 1, goal: "maintenance" } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    def stub_maintenance_activities(has_changes: false, success: true, completion_success: true, create_result: { agent_run_id: 42 })
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then create_result
        when "Activities::RunAgentActivity" then { success: success, has_changes: has_changes, output_present: true }
        when "Activities::CompleteMaintenanceRunActivity" then { agent_run_id: 42, success: completion_success }
        else {}
        end
      end
    end

    # @spec MAINT-040 MAINT-042
    it "allows every serial analyzer command budget plus collection overhead" do
      stub_maintenance_activities

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::CollectMaintenanceToolEvidenceActivity, { agent_run_id: 42 },
          timeout: MaintenanceRuns::ToolEvidence::ACTIVITY_TIMEOUT, retry_policy: described_class::NO_RETRY)
      serial_command_budget = MaintenanceRuns::ToolEvidence::MAX_PACKAGE_SCOPES *
        MaintenanceRuns::ToolEvidence::ADAPTERS.sum do |adapter|
          MaintenanceRuns::ToolEvidence::PROVISION_TIMEOUT + (2 * MaintenanceRuns::ToolEvidence::VERSION_TIMEOUT) +
            (adapter.analyses.size * MaintenanceRuns::ToolEvidence::ANALYSIS_TIMEOUT)
        end
      expect(MaintenanceRuns::ToolEvidence::ACTIVITY_TIMEOUT).to eq(
        MaintenanceRuns::ToolEvidence::DISCOVERY_TIMEOUT + serial_command_budget +
          MaintenanceRuns::ToolEvidence::ACTIVITY_OVERHEAD
      )
    end

    # @spec MAINT-022 MAINT-040
    it "caps analyzer collection by the run's remaining execution budget" do
      allow(Temporalio::Workflow).to receive(:now).and_return(
        Time.zone.parse("2026-11-19 12:00:00"),
        Time.zone.parse("2026-11-19 12:01:40")
      )
      stub_maintenance_activities(create_result: { agent_run_id: 42, max_execution_seconds: 600 })

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity).with(
        Activities::CollectMaintenanceToolEvidenceActivity,
        { agent_run_id: 42, time_limit_seconds: 495 },
        timeout: 500,
        retry_policy: described_class::NO_RETRY
      )
    end

    it "does not schedule tool evidence collection when replaying a pre-patch history" do
      stub_maintenance_activities
      allow(Temporalio::Workflow).to receive(:patched).and_return(true)
      allow(Temporalio::Workflow).to receive(:patched)
        .with("agent-execution-maintenance-tool-evidence-v1").and_return(false)

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CollectMaintenanceToolEvidenceActivity, anything, anything)
      expect(workflow).to have_received(:run_activity)
        .with(Activities::RunAgentActivity, anything, anything)
    end

    # @spec MAINT-020
    it "completes report-only without PR creation even when the agent reports no changes" do
      stub_maintenance_activities(has_changes: false)

      result = workflow.execute(input)

      expect(result[:success]).to be true
      expect(workflow).to have_received(:run_activity)
        .with(Activities::CompleteMaintenanceRunActivity, { agent_run_id: 42, has_changes: false }, timeout: 30, retry_policy: described_class::NO_RETRY)
    end

    # @spec MAINT-073
    it "never pushes or creates a pull request for a maintenance run" do
      stub_maintenance_activities(has_changes: true)

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::PushBranchActivity, anything, timeout: anything)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CreatePullRequestActivity, anything, timeout: anything)
    end

    it "routes an agent write-boundary violation through the maintenance completion activity" do
      stub_maintenance_activities(has_changes: true)

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::CompleteMaintenanceRunActivity, { agent_run_id: 42, has_changes: true },
              timeout: 30, retry_policy: described_class::NO_RETRY)
    end

    # @spec MAINT-020
    it "returns failure when report-only completion detects a write-boundary violation" do
      stub_maintenance_activities(has_changes: true, completion_success: false)

      expect(workflow.execute(input)).to include(success: false, agent_run_id: 42)
    end
  end

  describe "review goal independent verification pilot" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "review", source_pull_request_number: 42 } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    def stub_pilot_activities(pipeline)
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::ResolveReviewPipelineActivity" then { pipeline: pipeline }
        when "Activities::RunVerifiedReviewActivity" then { agent_run_id: 42, outcome: "posted_findings" }
        when "Activities::CompleteReviewGoalActivity" then { agent_run_id: 42, success: true }
        when "Activities::RunAgentActivity" then { success: true }
        else {}
        end
      end
    end

    # @spec REVIEW-VERIFY-001
    it "runs the verified pipeline instead of the container agent when selected" do
      stub_pilot_activities("verified")

      result = workflow.execute(input)

      expect(result[:success]).to be true
      expect(workflow).to have_received(:run_activity)
        .with(Activities::RunVerifiedReviewActivity, { agent_run_id: 42 },
              hash_including(retry_policy: described_class::NO_RETRY))
      expect(workflow).to have_received(:run_activity)
        .with(Activities::CompleteReviewGoalActivity, { agent_run_id: 42 },
              timeout: 30, retry_policy: described_class::NO_RETRY)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::RunAgentActivity, anything, anything)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ProvisionContainerActivity, anything, anything)
    end

    # @spec REVIEW-VERIFY-001
    it "keeps the container reviewer when the pilot is not selected" do
      stub_pilot_activities("container")

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::RunAgentActivity, anything, anything)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::RunVerifiedReviewActivity, anything, anything)
    end
  end

  describe "RUN_AGENT_RETRY_POLICY" do
    it "allows 2 attempts for infrastructure-level recovery" do
      policy = described_class::RUN_AGENT_RETRY_POLICY
      expect(policy).to be_a(Temporalio::RetryPolicy)
      expect(policy.max_attempts).to eq(2)
    end
  end

  describe "heartbeat_timeout and retry_policy for RunAgentActivity" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "create_pr" } }

    before do
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    it "configures heartbeat_timeout and RUN_AGENT_RETRY_POLICY on RunAgentActivity" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity"
          expect(opts[:heartbeat_timeout]).to eq(120)
          expect(opts[:retry_policy]).to eq(described_class::RUN_AGENT_RETRY_POLICY)
          { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        else {}
        end
      end

      workflow.execute(input)
    end
  end

  describe "activity timeout for create_pr goal" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "create_pr" } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(AGENT_TIMEOUT_DEFAULT)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    it "uses default agent_timeout for create_pr goals" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 3 }
        when "Activities::RunAgentActivity"
          expect(opts[:start_to_close_timeout]).to eq(16_500) # (5400 * 3 attempts) + 300
          { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        else {}
        end
      end

      workflow.execute(input)
    end

    it "sizes the timeout using rate-limit fallback attempts from CreateAgentRunActivity" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity"
          { agent_run_id: 42, runner_attempt_count: 2 }
        when "Activities::RunAgentActivity"
          expect(opts[:start_to_close_timeout]).to eq(11_100) # (5400 * 2 attempts) + 300
          { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        else {}
        end
      end

      workflow.execute(input)
    end

    # @spec NO-OUTPUT-ISSUE-010
    it "allows no-output semantic assessment and cleanup to use their full activity budget" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::RunAgentActivity"
          { success: true, has_changes: false, output_present: true }
        else {}
        end
      end

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity).with(
        Activities::HandleNoOutputIssueRunActivity,
        { agent_run_id: 42, output_present: true }, timeout: 120
      )
    end
  end

  describe "no-output execution ownership" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "create_pr" } }
    let(:called_activities) { [] }
    let(:no_output_result) { { agent_run_id: 42, outcome: "execution_changed", skipped: true } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        called_activities << activity_class
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::RunAgentActivity" then { success: true, has_changes: false, output_present: true }
        when "Activities::HandleNoOutputIssueRunActivity" then no_output_result
        when "Activities::ResolveCleanupOwnershipActivity"
          { container: true, mcp_servers: true, services: true, worktree: true, janitor: true }
        else {}
        end
      end
    end

    # @spec NO-OUTPUT-ISSUE-013
    it "does not clean up resources belonging to the newer execution" do
      expect(workflow.execute(input)).to include(success: true, agent_run_id: 42, skipped: true, outcome: "execution_changed")
      expect(called_activities).not_to include(Activities::ResolveCleanupOwnershipActivity,
        Activities::CleanupContainerActivity, Activities::CleanupWorktreeActivity, Activities::EnqueueJanitorActivity)
    end

    # @spec NO-OUTPUT-ISSUE-013
    it "retains cleanup command behavior for histories without the ownership guard" do
      allow(Temporalio::Workflow).to receive(:patched).with("no-output-execution-ownership-v1").and_return(false)

      workflow.execute(input)

      expect(called_activities).to include(Activities::CleanupContainerActivity, Activities::CleanupWorktreeActivity)
    end

    # @spec NO-OUTPUT-ISSUE-013
    it "cleans up the original execution after its state changes to cancelled" do
      no_output_result.replace(agent_run_id: 42, outcome: "run_state_changed", skipped: true)

      expect(workflow.execute(input)).to include(skipped: true, outcome: "run_state_changed")
      expect(called_activities).to include(Activities::CleanupContainerActivity, Activities::CleanupWorktreeActivity)
    end

    context "with a legacy empty activity result" do
      let(:no_output_result) { nil }

      # @spec NO-OUTPUT-ISSUE-013
      it "preserves the recorded cleanup behavior" do
        workflow.execute(input)

        expect(called_activities).to include(Activities::CleanupContainerActivity, Activities::CleanupWorktreeActivity)
      end
    end

    # @spec NO-OUTPUT-ISSUE-013
    it "retains ordinary cleanup for previously supported no-output results" do
      no_output_result.replace(agent_run_id: 42, outcome: "needs_input")

      workflow.execute(input)

      expect(called_activities).to include(Activities::CleanupContainerActivity, Activities::CleanupWorktreeActivity)
    end
  end

  describe "verification browser patch guard" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "create_pr" } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive(:logger).and_return(Rails.logger)
    end

    def execute_create_pr_with_browser_guard(enabled:)
      activities = []
      allow(Temporalio::Workflow).to receive(:patched) do |guard_name|
        next enabled if guard_name == "agent-execution-provision-browser-container-v1"

        true
      end

      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        activities << activity_class

        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::RunAgentActivity" then { success: true, has_changes: false }
        else {}
        end
      end

      workflow.execute(input)
      activities
    end

    it "schedules ProvisionBrowserContainerActivity for new histories" do
      activities = execute_create_pr_with_browser_guard(enabled: true)

      expect(activities).to include(Activities::ProvisionBrowserContainerActivity)
    end

    it "skips ProvisionBrowserContainerActivity while replaying older histories" do
      activities = execute_create_pr_with_browser_guard(enabled: false)

      expect(activities).not_to include(Activities::ProvisionBrowserContainerActivity)
    end
  end

  describe "max_execution_seconds timeout capping" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "create_pr" } }

    before do
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    it "caps activity timeout by max_execution_seconds when it is smaller" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity"
          { agent_run_id: 42, runner_attempt_count: 3, agent_timeout_seconds: 7200, max_execution_seconds: 3600 }
        when "Activities::RunAgentActivity"
          # Without cap: (7200 * 3) + 300 = 21_900
          # With cap: 3600 + 300 = 3900
          expect(opts[:start_to_close_timeout]).to eq(3900)
          { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        else {}
        end
      end

      workflow.execute(input)
    end

    it "does not cap when max_execution_seconds is larger than computed timeout" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity"
          { agent_run_id: 42, runner_attempt_count: 1, agent_timeout_seconds: 3600, max_execution_seconds: 86_400 }
        when "Activities::RunAgentActivity"
          # Computed: (3600 * 1) + 300 = 3900
          # Cap: 86_400 + 300 = 86_700 (larger, so no cap)
          expect(opts[:start_to_close_timeout]).to eq(3900)
          { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        else {}
        end
      end

      workflow.execute(input)
    end

    it "does not cap when max_execution_seconds is nil" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity"
          { agent_run_id: 42, runner_attempt_count: 1, agent_timeout_seconds: 3600, max_execution_seconds: nil }
        when "Activities::RunAgentActivity"
          expect(opts[:start_to_close_timeout]).to eq(3900)
          { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        else {}
        end
      end

      workflow.execute(input)
    end

    it "uses a larger user override returned by CreateAgentRunActivity" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity"
          { agent_run_id: 42, runner_attempt_count: 1, agent_timeout_seconds: 3600, max_execution_seconds: 7200 }
        when "Activities::RunAgentActivity"
          expect(opts[:start_to_close_timeout]).to eq(3900)
          { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        else {}
        end
      end

      workflow.execute(input)
    end
  end

  describe "existing PR follow-up reviews" do
    let(:input) { { project_id: 1, issue_id: 1, source_pull_request_number: 42 } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    def stub_existing_pr_followup(pr_review_phase:, complete_result: nil)
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::ProvisionServicesActivity" then {}
        when "Activities::ProvisionContainerActivity" then {}
        when "Activities::CloneRepoActivity" then {}
        when "Activities::RebaseBranchActivity" then { rebase_succeeded: true }
        when "Activities::PreparePrPromptActivity" then { review_thread_ids: [ "thread_1" ] }
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        when "Activities::PushBranchActivity" then {}
        when "Activities::ResolveReviewThreadsActivity" then {}
        when "Activities::CompleteExistingPrRunActivity" then complete_result || { pr_review_phase: pr_review_phase }
        when "Activities::RequestReviewActivity" then {}
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        else {}
        end
      end
    end

    def stub_existing_pr_followup_without_review_threads
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::ProvisionServicesActivity" then {}
        when "Activities::ProvisionContainerActivity" then {}
        when "Activities::CloneRepoActivity" then {}
        when "Activities::RebaseBranchActivity" then { rebase_succeeded: true }
        when "Activities::PreparePrPromptActivity" then { review_thread_ids: [] }
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        when "Activities::PushBranchActivity" then {}
        when "Activities::CompleteExistingPrRunActivity" then { pr_review_phase: "ready" }
        when "Activities::RequestReviewActivity" then {}
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        else {}
        end
      end
    end

    def stub_existing_pr_followup_with_focus(expected_focus)
      allow(workflow).to receive(:run_activity) do |activity_class, input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1, focus: expected_focus }
        when "Activities::ProvisionServicesActivity",
          "Activities::ProvisionContainerActivity",
          "Activities::CloneRepoActivity",
          "Activities::PushBranchActivity",
          "Activities::CompleteExistingPrRunActivity",
          "Activities::RequestReviewActivity",
          "Activities::CleanupContainerActivity",
          "Activities::CleanupServicesActivity",
          "Activities::CleanupWorktreeActivity"
          {}
        when "Activities::RebaseBranchActivity" then { rebase_succeeded: true }
        when "Activities::PreparePrPromptActivity"
          expect(input[:focus]).to eq(expected_focus)
          { review_thread_ids: [] }
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        else {}
        end
      end
    end

    def stub_direct_start_with_focus(expected_focus)
      allow(workflow).to receive(:run_activity) do |activity_class, input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity"
          expect(input[:focus]).to eq(expected_focus)
          { agent_run_id: 42, runner_attempt_count: 1, focus: expected_focus }
        when "Activities::ProvisionServicesActivity",
          "Activities::ProvisionContainerActivity",
          "Activities::CloneRepoActivity",
          "Activities::PushBranchActivity",
          "Activities::CompleteExistingPrRunActivity",
          "Activities::RequestReviewActivity",
          "Activities::CleanupContainerActivity",
          "Activities::CleanupServicesActivity",
          "Activities::CleanupWorktreeActivity"
          {}
        when "Activities::RebaseBranchActivity" then { rebase_succeeded: true }
        when "Activities::PreparePrPromptActivity" then { review_thread_ids: [] }
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        else {}
        end
      end
    end

    it "forwards workflow focus input to CreateAgentRunActivity for direct starts" do
      stub_direct_start_with_focus("ci_fix")

      workflow.execute(input.merge(focus: "ci_fix"))

      expect(workflow).to have_received(:run_activity)
        .with(Activities::CreateAgentRunActivity, hash_including(focus: "ci_fix"), timeout: 30)
    end

    it "passes focus through to PreparePrPromptActivity" do
      stub_existing_pr_followup_with_focus("ci_fix")

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::PreparePrPromptActivity,
          hash_including(agent_run_id: 42, focus: "ci_fix", rebase_succeeded: true),
          timeout: 60)
    end

    it "re-requests a review-bot review after pushing commits to a ready PR" do
      stub_existing_pr_followup(pr_review_phase: "ready")

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::RequestReviewActivity,
          { project_id: 1, pr_number: 42 },
          timeout: 60)
    end

    it "does not request a review-bot review after pushing commits to a merged PR" do
      stub_existing_pr_followup(pr_review_phase: "merged")

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::RequestReviewActivity, any_args)
    end

    it "skips existing-PR post-processing when completion reports a finished run without a PR" do
      stub_existing_pr_followup(
        pr_review_phase: "ready",
        complete_result: { pr_review_phase: "ready", skipped: true, cancelled: true }
      )

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::RequestReviewActivity, any_args)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::DraftDecisionRecordActivity, any_args)
    end

    # @spec FOCUSED-RUN-011
    it "resolves a repaired captured thread after an evidence-backed assessment" do
      stub_existing_pr_followup(pr_review_phase: "ready")
      allow(workflow).to receive(:run_activity)
        .with(Activities::AssessFollowupReviewThreadsActivity, any_args)
        .and_return(authorized: true, head_sha: "current-head", thread_ids: [ "thread_1" ],
          rationales: { "thread_1" => "The current head repairs the validation path." },
          thread_versions: { "thread_1" => thread_version })

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::ResolveReviewThreadsActivity,
          { agent_run_id: 42, thread_ids: [ "thread_1" ], expected_head_sha: "current-head",
            rationales: { "thread_1" => "The current head repairs the validation path." },
            thread_versions: { "thread_1" => thread_version } }, timeout: 60)
    end

    # Stubs the real SDK boundary (Temporalio::Workflow.execute_activity) instead of
    # run_activity, so run_activity's actual deep_symbolize_keys normalization runs on the
    # assessment result: nested Hash String keys become Symbols while the thread_ids
    # Array's String elements are untouched. A validator that looked up either map by
    # the original String thread_id would reject every genuine assessment.
    # @spec FOCUSED-RUN-011
    it "resolves a repaired finding once BaseWorkflow#run_activity symbolizes the rationale map's keys" do
      allow(Temporalio::Workflow).to receive(:execute_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::AssessFollowupReviewThreadsActivity"
          { "authorized" => true, "head_sha" => "current-head", "thread_ids" => [ "thread_1" ],
            "rationales" => { "thread_1" => "The current head repairs the validation path." },
            "thread_versions" => { "thread_1" => thread_version } }
        when "Activities::ResolveReviewThreadsActivity"
          {}
        end
      end

      workflow.send(:resolve_followup_review_threads_with_evidence, 42, [ "thread_1" ])

      expect(Temporalio::Workflow).to have_received(:execute_activity)
        .with(Activities::ResolveReviewThreadsActivity,
          { agent_run_id: 42, thread_ids: [ "thread_1" ], expected_head_sha: "current-head",
            rationales: { "thread_1" => "The current head repairs the validation path." },
            thread_versions: { "thread_1" => thread_version } }, any_args)
    end

    it "does not resolve review threads after pushing commits when the prompt captured none" do
      stub_existing_pr_followup_without_review_threads

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ResolveReviewThreadsActivity, anything, timeout: anything)
    end

    it "keeps findings actionable when verification activity fails" do
      stub_existing_pr_followup(pr_review_phase: "ready")
      allow(workflow).to receive(:run_activity)
        .with(Activities::AssessFollowupReviewThreadsActivity, any_args)
        .and_raise(Temporalio::Error::ApplicationError.new("verification unavailable"))

      expect { workflow.execute(input) }.not_to raise_error
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ResolveReviewThreadsActivity, anything, timeout: anything)
    end

    it "replays the pre-assessment resolution command when the compatibility guard is absent" do
      allow(Temporalio::Workflow).to receive(:patched).and_return(false)
      stub_existing_pr_followup(pr_review_phase: "ready")

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::ResolveReviewThreadsActivity,
          { agent_run_id: 42, thread_ids: [ "thread_1" ] }, timeout: 60)
    end

    it "keeps the existing-PR completion envelope on its existing queue, deadline, and retry policy" do # @spec TEMPORAL-ORCHESTRATION-018
      stub_existing_pr_followup(pr_review_phase: "ready")

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::CompleteExistingPrRunActivity, { agent_run_id: 42 }, timeout: 60)
      # The completion activity keeps its default retry policy and stays on
      # the agent queue — its bounded control bookkeeping is the only thing
      # allowed on the poll queue.
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CompleteExistingPrRunActivity, anything, hash_including(:retry_policy, :task_queue))
    end

    def stub_existing_pr_scope_stop(called_activities: nil, explanation: "out of scope")
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        called_activities&.<< (activity_class)
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::ProvisionServicesActivity" then {}
        when "Activities::ProvisionContainerActivity" then {}
        when "Activities::CloneRepoActivity" then {}
        when "Activities::RebaseBranchActivity" then { rebase_succeeded: true }
        when "Activities::PreparePrPromptActivity" then { review_thread_ids: [] }
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        when "Activities::PushBranchActivity" then {}
        when "Activities::ResolveReviewThreadsActivity" then {}
        when "Activities::CompleteExistingPrRunActivity"
          raise Temporalio::Error::ApplicationError.new(
            "Automatic conflict repair requires human review: #{explanation}",
            type: "ConflictRepairScopeRejected",
            non_retryable: true
          )
        when "Activities::ResolveCleanupOwnershipActivity"
          { container: true, mcp_servers: true, services: true, worktree: true, janitor: true }
        when "Activities::RetainContainerActivity" then { retained: true }
        else {}
        end
      end
    end

    it "publishes the typed ConflictRepairScopeRejected failure type for the run" do # @spec TEMPORAL-ORCHESTRATION-018
      stub_existing_pr_scope_stop(explanation: "Scope assessment returned an invalid response")

      expect { workflow.execute(input) }
        .to raise_error(Temporalio::Error::ApplicationError, /requires human review/)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::MarkAgentRunFailedActivity,
          hash_including(
            agent_run_id: 42,
            failure_type: "ConflictRepairScopeRejected"
          ), any_args)
    end

    it "retains diagnostic container ownership for the typed scope stop" do # @spec TEMPORAL-ORCHESTRATION-018
      called_activities = []
      stub_existing_pr_scope_stop(called_activities:)

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ApplicationError, /requires human review/)

      expect(called_activities).to include(Activities::RetainContainerActivity)
      expect(called_activities).to include(Activities::EnqueueJanitorActivity)
      expect(called_activities).not_to include(Activities::CleanupContainerActivity)
    end
  end

  describe "existing PR follow-up with no changes" do
    let(:input) { { project_id: 1, issue_id: 1, source_pull_request_number: 42 } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    def stub_no_changes_followup
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::ProvisionServicesActivity" then {}
        when "Activities::ProvisionContainerActivity" then {}
        when "Activities::CloneRepoActivity" then {}
        when "Activities::RebaseBranchActivity" then { rebase_succeeded: true }
        when "Activities::PreparePrPromptActivity" then { includes_review_threads: true, review_thread_ids: [ "thread_1" ] }
        when "Activities::RunAgentActivity" then { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        when "Activities::RequestReviewActivity" then {}
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        else {}
        end
      end
    end

    def stub_no_changes_followup_with_marker
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::ProvisionServicesActivity" then {}
        when "Activities::ProvisionContainerActivity" then {}
        when "Activities::CloneRepoActivity" then {}
        when "Activities::RebaseBranchActivity" then { rebase_succeeded: true }
        when "Activities::PreparePrPromptActivity" then { includes_review_threads: true, review_thread_ids: [ "thread_1" ] }
        when "Activities::RunAgentActivity" then { success: true, has_changes: false, review_threads_already_addressed: true }
        when "Activities::ResolveReviewThreadsActivity" then {}
        when "Activities::MarkAgentRunCompleteActivity" then {}
        when "Activities::RequestReviewActivity" then {}
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        else {}
        end
      end
    end

    def stub_no_changes_followup_with_marker_without_review_thread_ids
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::ProvisionServicesActivity" then {}
        when "Activities::ProvisionContainerActivity" then {}
        when "Activities::CloneRepoActivity" then {}
        when "Activities::RebaseBranchActivity" then { rebase_succeeded: true }
        when "Activities::PreparePrPromptActivity" then { includes_review_threads: true, review_thread_ids: [] }
        when "Activities::RunAgentActivity" then { success: true, has_changes: false, review_threads_already_addressed: true }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        when "Activities::RequestReviewActivity" then {}
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        else {}
        end
      end
    end

    def stub_rebase_only_followup
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::ProvisionServicesActivity" then {}
        when "Activities::ProvisionContainerActivity" then {}
        when "Activities::CheckProxyHealthActivity" then {}
        when "Activities::CloneRepoActivity" then {}
        when "Activities::RebaseBranchActivity" then { rebase_succeeded: true, branch_changed: true }
        when "Activities::PreparePrPromptActivity" then { includes_review_threads: true, review_thread_ids: [ "thread_1" ] }
        when "Activities::RunAgentActivity" then { success: true, has_changes: false }
        when "Activities::PushBranchActivity" then {}
        when "Activities::CompleteExistingPrRunActivity" then { pr_review_phase: "ready" }
        when "Activities::RequestReviewActivity" then {}
        when "Activities::DraftDecisionRecordActivity" then {}
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        else {}
        end
      end
    end

    def stub_tdd_existing_pr_followup(tdd_phase:, queue_result: nil, complete_result: nil)
      allow(workflow).to receive(:run_activity) do |activity_class, input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity"
          { agent_run_id: 42, runner_attempt_count: 1, focus: "general", tdd_phase: tdd_phase, runner_id: 7 }
        when "Activities::ProvisionServicesActivity",
          "Activities::ProvisionContainerActivity",
          "Activities::CloneRepoActivity",
          "Activities::PushBranchActivity",
          "Activities::RequestReviewActivity",
          "Activities::DraftDecisionRecordActivity",
          "Activities::CleanupContainerActivity",
          "Activities::CleanupServicesActivity",
          "Activities::CleanupWorktreeActivity"
          {}
        when "Activities::RebaseBranchActivity" then { rebase_succeeded: true }
        when "Activities::PreparePrPromptActivity" then { review_thread_ids: [] }
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        when "Activities::CompleteExistingPrRunActivity" then complete_result || { pr_review_phase: "ready", tdd_returned_to_test_review: false }
        when "Activities::QueueAgentRunActivity"
          expect(input).to include(
            project_id: 1,
            issue_id: 1,
            source_pull_request_number: 42,
            goal: "create_pr",
            focus: "general",
            runner_id: 7,
            tdd_phase: "refactor"
          )
          queue_result || { agent_run_id: 43, queued: true }
        else {}
        end
      end
    end

    it "requests a review-bot review even when the agent makes no changes on an existing PR" do
      stub_no_changes_followup

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::RequestReviewActivity,
          { project_id: 1, pr_number: 42 },
          timeout: 60)
    end

    it "skips review-bot review when no-change completion reports cancellation" do
      stub_no_changes_followup
      allow(workflow).to receive(:run_activity)
        .with(Activities::MarkAgentRunCompleteActivity, any_args)
        .and_return({ agent_run_id: 42, skipped: true, cancelled: true })

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::RequestReviewActivity, any_args)
    end

    # @spec FOCUSED-RUN-011
    it "resolves a supported no-code disposition after assessment" do
      stub_no_changes_followup_with_marker
      allow(workflow).to receive(:run_activity)
        .with(Activities::AssessFollowupReviewThreadsActivity, any_args)
        .and_return(authorized: true, head_sha: "current-head", thread_ids: [ "thread_1" ],
          rationales: { "thread_1" => "The finding is already fixed at the current head." },
          thread_versions: { "thread_1" => thread_version })

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::ResolveReviewThreadsActivity, hash_including(expected_head_sha: "current-head"), timeout: 60)
    end

    it "does not resolve review threads on a no-change PR follow-up unless the prompt included review threads" do
      stub_no_changes_followup

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ResolveReviewThreadsActivity, anything, timeout: anything)
    end

    it "does not resolve review threads on a no-change PR follow-up when the prompt captured no thread ids" do
      stub_no_changes_followup_with_marker_without_review_thread_ids

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ResolveReviewThreadsActivity, anything, timeout: anything)
    end

    it "keeps findings actionable when assessment lacks an explanation" do
      stub_no_changes_followup_with_marker
      allow(workflow).to receive(:run_activity)
        .with(Activities::AssessFollowupReviewThreadsActivity, any_args)
        .and_return(authorized: true, head_sha: "current-head", thread_ids: [ "thread_1" ], rationales: { "thread_1" => "" })

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ResolveReviewThreadsActivity, anything, timeout: anything)
    end

    # @spec FOCUSED-RUN-011
    it "replays the pre-#5288 no-change resolution command when the compatibility guard is absent" do
      allow(Temporalio::Workflow).to receive(:patched).and_return(false)
      stub_no_changes_followup_with_marker

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::ResolveReviewThreadsActivity,
          { agent_run_id: 42, thread_ids: [ "thread_1" ] }, timeout: 60)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::AssessFollowupReviewThreadsActivity, any_args)
    end

    # @spec FOCUSED-RUN-011
    it "does not replay the legacy resolution when the agent did not report the feedback addressed" do
      allow(Temporalio::Workflow).to receive(:patched).and_return(false)
      stub_no_changes_followup

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ResolveReviewThreadsActivity, anything, timeout: anything)
    end

    it "pushes an automatic rebase even when the agent makes no additional changes" do
      stub_rebase_only_followup

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::PushBranchActivity,
          { agent_run_id: 42 },
          timeout: 60,
          heartbeat_timeout: described_class::DEFAULT_HEARTBEAT_TIMEOUT)
      expect(workflow).to have_received(:run_activity)
        .with(Activities::CompleteExistingPrRunActivity,
          { agent_run_id: 42 },
          timeout: 60)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::MarkAgentRunCompleteActivity,
          { agent_run_id: 42, reason: "no_changes" },
          timeout: 30)
    end

    # @spec FOCUSED-RUN-011
    it "keeps captured review threads open after a rebase-only head update" do
      stub_rebase_only_followup

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ResolveReviewThreadsActivity, anything, timeout: anything)
    end

    it "queues a refactor follow-up after a successful test_fixing run" do
      stub_tdd_existing_pr_followup(tdd_phase: "test_fixing")

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::QueueAgentRunActivity,
          hash_including(
            project_id: 1,
            issue_id: 1,
            source_pull_request_number: 42,
            tdd_phase: "refactor"
          ),
          timeout: 30)
    end

    it "queues one refactor follow-up after a no-change test_fixing run" do # @spec TEMPORAL-ORCHESTRATION-019
      stub_tdd_existing_pr_followup(tdd_phase: "test_fixing")
      allow(workflow).to receive(:run_activity)
        .with(Activities::RunAgentActivity, any_args)
        .and_return({ success: true, has_changes: false })

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::QueueAgentRunActivity,
          hash_including(tdd_phase: "refactor", runner_id: 7), timeout: 30).once
    end

    it "does not queue a refactor follow-up when the run returned the PR to test review" do
      stub_tdd_existing_pr_followup(
        tdd_phase: "test_fixing",
        complete_result: { pr_review_phase: "ready", tdd_returned_to_test_review: true }
      )

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::QueueAgentRunActivity, anything, timeout: 30)
    end

    it "does not queue another follow-up after a refactor run" do
      stub_tdd_existing_pr_followup(tdd_phase: "refactor")

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::QueueAgentRunActivity, anything, timeout: 30)
    end

    it "does not queue a refactor follow-up for a no-change test_fixing run that returned to test review" do
      stub_tdd_existing_pr_followup(tdd_phase: "test_fixing")
      allow(workflow).to receive(:run_activity)
        .with(Activities::RunAgentActivity, any_args)
        .and_return({ success: true, has_changes: false })
      allow(workflow).to receive(:run_activity)
        .with(Activities::MarkAgentRunCompleteActivity, any_args)
        .and_return({ agent_run_id: 42, skipped: false, cancelled: false, tdd_returned_to_test_review: true })

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::QueueAgentRunActivity, anything, timeout: 30)
    end

    it "does not queue a refactor follow-up when a no-change test_fixing run was cancelled" do # @spec TEMPORAL-ORCHESTRATION-019
      stub_tdd_existing_pr_followup(tdd_phase: "test_fixing")
      allow(workflow).to receive(:run_activity)
        .with(Activities::RunAgentActivity, any_args)
        .and_return({ success: true, has_changes: false })
      allow(workflow).to receive(:run_activity)
        .with(Activities::MarkAgentRunCompleteActivity, any_args)
        .and_return({ agent_run_id: 42, skipped: true, cancelled: true })

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::QueueAgentRunActivity, anything, timeout: 30)
    end
  end

  describe "new PR creation review-bot request" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "create_pr" } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    def stub_new_pr_creation
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::ProvisionServicesActivity" then {}
        when "Activities::ProvisionContainerActivity" then {}
        when "Activities::CheckProxyHealthActivity" then {}
        when "Activities::CloneRepoActivity" then {}
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        when "Activities::PushBranchActivity" then {}
        when "Activities::CreatePullRequestActivity"
          { pull_request_url: "https://github.com/o/r/pull/99", pull_request_number: 99 }
        when "Activities::ReconcilePartialCloseoutActivity"
          { agent_run_id: 42, status: "reconciled", gaps_remain: false }
        when "Activities::UpdateIssueWithPrActivity" then {}
        when "Activities::RequestReviewActivity" then {}
        when "Activities::CaptureScreenshotsActivity" then { status: "captured", screenshot_count: 2 }
        when "Activities::DraftDecisionRecordActivity" then {}
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        when "Activities::EnqueueJanitorActivity" then {}
        else {}
        end
      end
    end

    def stub_new_pr_creation_with_screenshot_failure
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::ProvisionServicesActivity" then {}
        when "Activities::ProvisionContainerActivity" then {}
        when "Activities::CheckProxyHealthActivity" then {}
        when "Activities::CloneRepoActivity" then {}
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        when "Activities::PushBranchActivity" then {}
        when "Activities::CreatePullRequestActivity"
          { pull_request_url: "https://github.com/o/r/pull/99", pull_request_number: 99 }
        when "Activities::ReconcilePartialCloseoutActivity"
          { agent_run_id: 42, status: "reconciled", gaps_remain: false }
        when "Activities::UpdateIssueWithPrActivity" then {}
        when "Activities::RequestReviewActivity" then {}
        when "Activities::CaptureScreenshotsActivity"
          raise StandardError, "chrome unreachable"
        when "Activities::DraftDecisionRecordActivity" then {}
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        when "Activities::EnqueueJanitorActivity" then {}
        else {}
        end
      end
    end

    it "requests a review-bot review on the newly created PR without hardcoded reviewers" do
      stub_new_pr_creation

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::RequestReviewActivity,
          { project_id: 1, pr_number: 99 },
          timeout: 60)
    end

    it "captures screenshots after PR creation" do
      stub_new_pr_creation

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::CaptureScreenshotsActivity,
          { agent_run_id: 42 },
          timeout: 900,
          heartbeat_timeout: described_class::DEFAULT_HEARTBEAT_TIMEOUT,
          retry_policy: described_class::NO_RETRY)
    end

    it "does not fail the workflow when screenshot capture fails" do
      stub_new_pr_creation_with_screenshot_failure

      result = workflow.execute(input)

      expect(result[:success]).to be true
      expect(workflow).to have_received(:run_activity)
        .with(Activities::DraftDecisionRecordActivity,
          { agent_run_id: 42 },
          timeout: 60,
          retry_policy: described_class::NO_RETRY)
    end

    it "does not request a review-bot review when the agent produces no changes" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::RunAgentActivity" then { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        else {}
        end
      end

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::RequestReviewActivity, any_args)
    end

    it "skips PR post-processing when PR creation reports a finished run without a PR" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        when "Activities::CreatePullRequestActivity"
          { agent_run_id: 42, pull_request_url: nil, pull_request_number: nil, skipped: true, cancelled: true }
        else {}
        end
      end

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::UpdateIssueWithPrActivity, any_args)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::ReconcilePartialCloseoutActivity, any_args)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::RequestReviewActivity, any_args)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::DraftDecisionRecordActivity, any_args)
    end
  end

  describe "partial closeout reconciliation" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "create_pr" } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    def stub_new_pr_creation_with_reconciliation(reconcile_result, call_order = [])
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        call_order << activity_class.name
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::ProvisionServicesActivity" then {}
        when "Activities::ProvisionContainerActivity" then {}
        when "Activities::CheckProxyHealthActivity" then {}
        when "Activities::CloneRepoActivity" then {}
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        when "Activities::PushBranchActivity" then {}
        when "Activities::CreatePullRequestActivity"
          { pull_request_url: "https://github.com/o/r/pull/99", pull_request_number: 99 }
        when "Activities::ReconcilePartialCloseoutActivity" then reconcile_result
        when "Activities::AdvancePartialCloseoutActivity" then {}
        when "Activities::UpdateIssueWithPrActivity" then {}
        when "Activities::PostPartialCloseoutEvidenceActivity" then { agent_run_id: 42, posted: true }
        when "Activities::RequestReviewActivity" then {}
        when "Activities::CaptureScreenshotsActivity" then { status: "captured", screenshot_count: 2 }
        when "Activities::DraftDecisionRecordActivity" then {}
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        when "Activities::EnqueueJanitorActivity" then {}
        else {}
        end
      end
    end

    # @spec NO-OUTPUT-ISSUE-007
    it "allows request cleanup and reconciliation to finish within the activity deadline" do
      stub_new_pr_creation_with_reconciliation(
        { agent_run_id: 42, status: "reconciled", gaps_remain: false }
      )

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::ReconcilePartialCloseoutActivity, { agent_run_id: 42 }, timeout: 120)
    end

    it "reconciles remaining gaps before completing the parent issue" do
      call_order = []
      stub_new_pr_creation_with_reconciliation(
        { agent_run_id: 42, status: "reconciled", gaps_remain: false }, call_order
      )

      workflow.execute(input)

      expect(call_order.index("Activities::ReconcilePartialCloseoutActivity"))
        .to be < call_order.index("Activities::UpdateIssueWithPrActivity")
    end

    # @spec PARTIAL-CLOSEOUT-024
    it "advances a gap-free closeout only after PR creation has completed the source run" do
      call_order = []
      stub_new_pr_creation_with_reconciliation(
        { agent_run_id: 42, status: "reconciled", gaps_remain: false }, call_order
      )

      workflow.execute(input)

      expect(call_order.index("Activities::ReconcilePartialCloseoutActivity"))
        .to be < call_order.index("Activities::AdvancePartialCloseoutActivity")
      expect(call_order.index("Activities::AdvancePartialCloseoutActivity"))
        .to be < call_order.index("Activities::UpdateIssueWithPrActivity")
    end

    it "completes the parent issue when reconciliation confirms a full closeout" do
      stub_new_pr_creation_with_reconciliation({ agent_run_id: 42, status: "reconciled", gaps_remain: false })

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::UpdateIssueWithPrActivity,
          { agent_run_id: 42, pull_request_url: "https://github.com/o/r/pull/99" },
          timeout: 30)
    end

    # @spec NO-OUTPUT-ISSUE-007
    it "keeps the parent issue incomplete when agent-owned gaps remain" do
      stub_new_pr_creation_with_reconciliation({ agent_run_id: 42, status: "reconciled", gaps_remain: true })

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::UpdateIssueWithPrActivity, any_args)
      expect(workflow).to have_received(:run_activity)
        .with(Activities::PostPartialCloseoutEvidenceActivity,
          { agent_run_id: 42, pull_request_url: "https://github.com/o/r/pull/99" },
          timeout: 30)
    end

    # @spec NO-OUTPUT-ISSUE-007
    it "keeps the parent issue incomplete when operator prerequisites remain" do
      stub_new_pr_creation_with_reconciliation({ agent_run_id: 42, status: "awaiting_operator", gaps_remain: true })

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::UpdateIssueWithPrActivity, any_args)
      expect(workflow).to have_received(:run_activity)
        .with(Activities::PostPartialCloseoutEvidenceActivity, any_args)
    end

    it "does not run the partial evidence activity on a full closeout" do
      stub_new_pr_creation_with_reconciliation({ agent_run_id: 42, status: "reconciled", gaps_remain: false })

      workflow.execute(input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::PostPartialCloseoutEvidenceActivity, any_args)
    end

    it "still requests a review-bot review on the partial closeout PR" do
      stub_new_pr_creation_with_reconciliation({ agent_run_id: 42, status: "awaiting_operator", gaps_remain: true })

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::RequestReviewActivity,
          { project_id: 1, pr_number: 99 },
          timeout: 60)
    end
  end

  describe "partial closeout reconciliation patch guard" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "create_pr" } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive(:logger).and_return(Rails.logger)
    end

    def execute_create_pr_with_partial_closeout_guard(enabled:)
      activities = []
      allow(Temporalio::Workflow).to receive(:patched) do |guard_name|
        next enabled if guard_name == "partial-closeout-reconciliation-v1"

        true
      end

      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        activities << activity_class

        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, runner_attempt_count: 1 }
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        when "Activities::CreatePullRequestActivity"
          { pull_request_url: "https://github.com/o/r/pull/99", pull_request_number: 99 }
        when "Activities::ReconcilePartialCloseoutActivity"
          { agent_run_id: 42, status: "reconciled", gaps_remain: false }
        when "Activities::PostPartialCloseoutEvidenceActivity" then { agent_run_id: 42, posted: true }
        else {}
        end
      end

      workflow.execute(input)
      activities
    end

    it "schedules ReconcilePartialCloseoutActivity for new histories" do
      activities = execute_create_pr_with_partial_closeout_guard(enabled: true)

      expect(activities).to include(Activities::ReconcilePartialCloseoutActivity)
    end

    it "skips ReconcilePartialCloseoutActivity while replaying pre-marker histories" do
      activities = execute_create_pr_with_partial_closeout_guard(enabled: false)

      expect(activities).not_to include(Activities::ReconcilePartialCloseoutActivity)
      expect(activities).to include(Activities::UpdateIssueWithPrActivity)
    end
  end

  describe "ensure block cleanup and janitor enqueue" do
    let(:input) { { project_id: 1, issue_id: 1 } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    def stub_successful_run
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        when "Activities::ResolveCleanupOwnershipActivity"
          { container: true, mcp_servers: true, services: true, worktree: true, janitor: true }
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        when "Activities::EnqueueJanitorActivity" then { agent_run_id: 42 }
        else {}
        end
      end
    end

    def expect_cleanup_activities_with_cancellation(detached_cancellation)
      [
        Activities::CleanupMcpServersActivity,
        Activities::CleanupContainerActivity,
        Activities::CleanupServicesActivity,
        Activities::CleanupWorktreeActivity,
        Activities::EnqueueJanitorActivity
      ].each do |activity_class|
        expect(workflow).to have_received(:run_activity)
          .with(activity_class, anything, hash_including(cancellation: detached_cancellation))
      end
    end

    def stub_canceled_run_with_cleanup
      allow(workflow).to receive(:run_activity).and_return({})
      allow(workflow).to receive(:run_activity)
        .with(Activities::CreateAgentRunActivity, anything, timeout: 30)
        .and_return(agent_run_id: 42)
      allow(workflow).to receive(:run_activity)
        .with(Activities::ResolveCleanupOwnershipActivity, anything, anything)
        .and_return(container: true, mcp_servers: true, services: true, worktree: true, janitor: true)
      allow(workflow).to receive(:run_activity)
        .with(Activities::RunAgentActivity, anything, anything)
        .and_raise(Temporalio::Error::CanceledError, "workflow canceled")
    end

    it "enqueues the janitor activity in the ensure block" do
      stub_successful_run

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::EnqueueJanitorActivity,
              { agent_run_id: 42 },
              timeout: 300,
              cancellation: an_instance_of(Temporalio::Cancellation),
              start_to_close_timeout: 10,
              retry_policy: an_instance_of(Temporalio::RetryPolicy),
              task_queue: Paid::POLL_TASK_QUEUE,
              schedule_to_close_timeout: 120)
    end

    it "invokes cleanup activities with CLEANUP_RETRY_POLICY and schedule_to_close_timeout" do
      stub_successful_run

      workflow.execute(input)

      [
        Activities::CleanupMcpServersActivity,
        Activities::CleanupContainerActivity,
        Activities::CleanupServicesActivity,
        Activities::CleanupWorktreeActivity
      ].each do |activity_class|
        expect(workflow).to have_received(:run_activity)
          .with(activity_class, { agent_run_id: 42 },
                timeout: 300,
                cancellation: an_instance_of(Temporalio::Cancellation),
                start_to_close_timeout: 120, schedule_to_close_timeout: 300,
                retry_policy: described_class::CLEANUP_RETRY_POLICY)
      end
    end

    it "uses detached cancellation for cleanup and janitor activities after cancellation" do
      detached_cancellation = instance_double(Temporalio::Cancellation)
      allow(Temporalio::Cancellation).to receive(:new).and_return([ detached_cancellation, -> { } ])
      stub_canceled_run_with_cleanup

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::CanceledError)

      expect_cleanup_activities_with_cancellation(detached_cancellation)
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::MarkAgentRunFailedActivity, any_args)
    end

    it "does not enqueue janitor when agent_run_id is nil" do
      janitor_calls = []
      allow(workflow).to receive(:run_activity) do |activity_class, input, **opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: nil }
        when "Activities::RunAgentActivity"
          raise Temporalio::Error::ApplicationError.new("failed", type: "AgentExecutionFailed")
        when "Activities::MarkAgentRunFailedActivity" then {}
        else
          janitor_calls << { class: activity_class, input: input, opts: opts }
          {}
        end
      end

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ApplicationError)

      janitor_enqueued = janitor_calls.any? { |c| c[:class] == Activities::EnqueueJanitorActivity }
      expect(janitor_enqueued).to be false
    end

    it "skips cleanup activities when agent_run_id is nil" do
      called_activities = []
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        called_activities << activity_class
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: nil }
        when "Activities::RunAgentActivity"
          raise Temporalio::Error::ApplicationError.new("failed", type: "AgentExecutionFailed")
        else {}
        end
      end

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ApplicationError)

      skipped = [ Activities::CleanupMcpServersActivity, Activities::CleanupContainerActivity, Activities::CleanupServicesActivity,
                  Activities::CleanupWorktreeActivity, Activities::EnqueueJanitorActivity ]
      expect(called_activities & skipped).to be_empty
    end
  end

  describe "container retention for unknown post-agent failures" do
    let(:input) { { project_id: 1, issue_id: 1 } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    def stub_post_agent_failure(called_activities, retain_error: nil, retain_result: { agent_run_id: 42, retained: true })
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        called_activities << activity_class
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        when "Activities::PushBranchActivity"
          raise Temporalio::Error::ApplicationError.new("Push failed", type: "PushError")
        when "Activities::MarkAgentRunFailedActivity" then {}
        when "Activities::RetainContainerActivity"
          raise retain_error if retain_error
          retain_result
        when "Activities::ResolveCleanupOwnershipActivity"
          { container: true, mcp_servers: true, services: true, worktree: true, janitor: true }
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        when "Activities::EnqueueJanitorActivity" then {}
        else {}
        end
      end
    end

    it "retains the container when agent succeeded but post-agent step fails" do
      called_activities = []
      stub_post_agent_failure(called_activities)

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ApplicationError)

      expect(called_activities).to include(Activities::RetainContainerActivity)
      expect(called_activities).not_to include(Activities::CleanupContainerActivity)
    end

    def stub_known_agent_failure(called_activities)
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        called_activities << activity_class
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity"
          raise Temporalio::Error::ApplicationError.new(
            "All providers exhausted", type: "AllProvidersExhausted", non_retryable: true
          )
        when "Activities::MarkAgentRunFailedActivity" then {}
        when "Activities::ResolveCleanupOwnershipActivity"
          { container: true, mcp_servers: true, services: true, worktree: true, janitor: true }
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        when "Activities::EnqueueJanitorActivity" then {}
        else {}
        end
      end
    end

    def stub_successful_completion(called_activities)
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        called_activities << activity_class
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        when "Activities::ResolveCleanupOwnershipActivity"
          { container: true, mcp_servers: true, services: true, worktree: true, janitor: true }
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        when "Activities::EnqueueJanitorActivity" then {}
        else {}
        end
      end
    end

    it "cleans up normally when agent step fails (known failure)" do
      called_activities = []
      stub_known_agent_failure(called_activities)

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ApplicationError)

      expect(called_activities).to include(Activities::CleanupContainerActivity)
      expect(called_activities).not_to include(Activities::RetainContainerActivity)
    end

    it "cleans up normally on success (no workflow error)" do
      called_activities = []
      stub_successful_completion(called_activities)

      workflow.execute(input)

      expect(called_activities).to include(Activities::CleanupContainerActivity)
      expect(called_activities).not_to include(Activities::RetainContainerActivity)
    end

    it "short-circuits when the run is paused by a guardrail" do
      called_activities = []
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        called_activities << activity_class
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: false, paused: true, agent_run_id: 42 }
        when "Activities::CleanupContainerActivity" then {}
        when "Activities::CleanupServicesActivity" then {}
        when "Activities::CleanupWorktreeActivity" then {}
        when "Activities::EnqueueJanitorActivity" then {}
        else {}
        end
      end

      result = workflow.execute(input)

      expect(result).to include(success: false, paused: true, agent_run_id: 42)
      expect(called_activities).not_to include(Activities::MarkAgentRunCompleteActivity)
      expect(called_activities).not_to include(Activities::MarkAgentRunFailedActivity)
    end

    it "short-circuits when create-agent-run pauses before execution starts" do
      called_activities = []
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        called_activities << activity_class
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42, paused: true }
        else
          {}
        end
      end

      result = workflow.execute(input)

      expect(result).to include(success: false, paused: true, agent_run_id: 42)
      # The startup CreateAgentRunActivity runs first; the workflow returns
      # before the quality gate / run-agent body, but the ensure block still
      # runs cleanup. Cleanup is safe even when nothing was provisioned:
      # CleanupContainerActivity / CleanupWorktreeActivity / CleanupServices
      # are idempotent no-ops on rows with no resources to release, and
      # EnqueueJanitorActivity is a no-op when there's nothing to clean.
      expect(called_activities.first).to eq(Activities::CreateAgentRunActivity)
      expect(called_activities).not_to include(Activities::MarkAgentRunCompleteActivity)
      expect(called_activities).not_to include(Activities::MarkAgentRunFailedActivity)
      expect(called_activities).not_to include(Activities::RunAgentActivity)
    end

    it "falls back to cleanup when RetainContainerActivity fails" do
      called_activities = []
      stub_post_agent_failure(called_activities, retain_error: StandardError.new("DB write failed"))

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ApplicationError)

      expect(called_activities).to include(Activities::RetainContainerActivity)
      expect(called_activities).to include(Activities::CleanupContainerActivity)
    end

    it "falls back to cleanup when RetainContainerActivity returns retained: false" do
      called_activities = []
      stub_post_agent_failure(called_activities, retain_result: { agent_run_id: 42, retained: false })

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ApplicationError)

      expect(called_activities).to include(Activities::RetainContainerActivity)
      expect(called_activities).to include(Activities::CleanupContainerActivity)
    end
  end

  describe "PROXY_HEALTH_RETRY_POLICY" do
    it "uses CheckProxyHealthActivity constants for backoff" do
      policy = described_class::PROXY_HEALTH_RETRY_POLICY
      expect(policy).to be_a(Temporalio::RetryPolicy)
      expect(policy.initial_interval).to eq(Activities::CheckProxyHealthActivity::INITIAL_POLL_INTERVAL)
      expect(policy.max_interval).to eq(Activities::CheckProxyHealthActivity::MAX_POLL_INTERVAL)
      expect(policy.backoff_coefficient).to eq(Activities::CheckProxyHealthActivity::BACKOFF_MULTIPLIER)
      expect(policy.max_attempts).to eq(0)
    end
  end

  describe "PROXY_HEALTH_TIMEOUT" do
    it "equals CheckProxyHealthActivity::MAX_WAIT_SECONDS" do
      expect(described_class::PROXY_HEALTH_TIMEOUT).to eq(
        Activities::CheckProxyHealthActivity::MAX_WAIT_SECONDS
      )
    end
  end

  describe "proxy health check before clone" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "create_pr" } }

    before do
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    it "invokes CheckProxyHealthActivity before CloneRepoActivity" do
      call_order = []
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        call_order << activity_class.name
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        else {}
        end
      end

      workflow.execute(input)

      health_idx = call_order.index("Activities::CheckProxyHealthActivity")
      clone_idx = call_order.index("Activities::CloneRepoActivity")
      expect(health_idx).not_to be_nil
      expect(clone_idx).not_to be_nil
      expect(health_idx).to be < clone_idx
    end

    it "passes expected timeout and retry options to CheckProxyHealthActivity" do
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::CheckProxyHealthActivity"
          expect(opts[:start_to_close_timeout]).to eq(30)
          expect(opts[:schedule_to_close_timeout]).to eq(described_class::PROXY_HEALTH_TIMEOUT)
          expect(opts[:retry_policy]).to eq(described_class::PROXY_HEALTH_RETRY_POLICY)
          { healthy: true }
        when "Activities::RunAgentActivity" then { success: true, has_changes: false }
        when "Activities::MarkAgentRunCompleteActivity" then {}
        else {}
        end
      end

      workflow.execute(input)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::CheckProxyHealthActivity, { agent_run_id: 42 },
              start_to_close_timeout: 30,
              schedule_to_close_timeout: described_class::PROXY_HEALTH_TIMEOUT,
              retry_policy: described_class::PROXY_HEALTH_RETRY_POLICY,
              task_queue: Paid::POLL_TASK_QUEUE)
    end

    it "skips health check for create_issue goal without source PR" do
      issue_input = { project_id: 1, issue_id: 1, goal: "create_issue" }
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: true }
        when "Activities::CompleteIssueGoalActivity" then { issue_created: true }
        else {}
        end
      end

      workflow.execute(issue_input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CheckProxyHealthActivity, anything, any_args)
    end

    it "skips health check for analyze_issue goal (direct activity route)" do
      issue_input = { project_id: 1, issue_id: 1, goal: "analyze_issue" }
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::AnalyzeIssueActivity"
          { agent_run_id: 42, sufficient_context: true }
        else {}
        end
      end

      workflow.execute(issue_input)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CheckProxyHealthActivity, anything, any_args)
    end
  end

  describe "proxy health check before push" do
    let(:input) { { project_id: 1, issue_id: 1, goal: "create_pr" } }

    before do
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    it "invokes CheckProxyHealthActivity before PushBranchActivity" do
      call_order = []
      allow(workflow).to receive(:run_activity) do |activity_class, _input, **_opts|
        call_order << activity_class.name
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then { agent_run_id: 42 }
        when "Activities::RunAgentActivity" then { success: true, has_changes: true }
        when "Activities::CreatePullRequestActivity"
          { pull_request_url: "https://github.com/o/r/pull/1", pull_request_number: 1 }
        else {}
        end
      end

      workflow.execute(input)

      # There should be two health checks — one before clone, one before push
      health_indices = call_order.each_index.select { |i| call_order[i] == "Activities::CheckProxyHealthActivity" }
      push_idx = call_order.index("Activities::PushBranchActivity")
      expect(health_indices.length).to eq(2)
      expect(push_idx).not_to be_nil
      expect(health_indices.last).to be < push_idx
    end
  end

  describe "#ensure_proxy_healthy timeout conversion" do
    let(:workflow) { described_class.new }

    before do
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: false)
    end

    def timeout_activity_error
      timeout_error = Temporalio::Error::TimeoutError.new(
        "schedule to close timeout",
        type: Temporalio::Error::TimeoutError::TimeoutType::SCHEDULE_TO_CLOSE,
        last_heartbeat_details: []
      )
      activity_error_wrapping(timeout_error, retry_state: Temporalio::Error::RetryState::TIMEOUT)
    end

    def config_activity_error
      app_error = Temporalio::Error::ApplicationError.new(
        "config error", type: "ProxyConfigurationError", non_retryable: true
      )
      activity_error_wrapping(app_error)
    end

    def activity_error_wrapping(cause, retry_state: Temporalio::Error::RetryState::NON_RETRYABLE_FAILURE)
      begin
        begin
          raise cause
        rescue
          raise Temporalio::Error::ActivityError.new(
            "activity failed",
            scheduled_event_id: 1, started_event_id: 2, identity: "",
            activity_type: "CheckProxyHealth", activity_id: "1",
            retry_state: retry_state
          )
        end
      rescue => e
        e
      end
    end

    it "converts Temporal TimeoutError to non-retryable ProxyUnavailable" do
      allow(workflow).to receive(:run_activity).and_raise(timeout_activity_error)

      expect {
        workflow.send(:ensure_proxy_healthy, 42)
      }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("ProxyUnavailable")
        expect(error.non_retryable).to be true
        expect(error.message).to include(described_class::PROXY_HEALTH_TIMEOUT.to_s)
      }
    end

    it "re-raises non-timeout ActivityErrors" do
      allow(workflow).to receive(:run_activity).and_raise(config_activity_error)

      expect {
        workflow.send(:ensure_proxy_healthy, 42)
      }.to raise_error(Temporalio::Error::ActivityError)
    end
  end

  describe "ProxyUnavailable as known failure" do
    it "includes ProxyUnavailable in KNOWN_FAILURE_TYPES" do
      expect(described_class::KNOWN_FAILURE_TYPES).to include("ProxyUnavailable")
    end

    it "does not retain container for ProxyUnavailable failure" do
      cause = Temporalio::Error::ApplicationError.new(
        "proxy unavailable", type: "ProxyUnavailable", non_retryable: true
      )
      error = begin
        begin
          raise cause
        rescue
          raise Temporalio::Error::ActivityError.new(
            "activity failed",
            scheduled_event_id: 1, started_event_id: 2, identity: "",
            activity_type: "CheckProxyHealth", activity_id: "1",
            retry_state: Temporalio::Error::RetryState::NON_RETRYABLE_FAILURE
          )
        end
      rescue => e
        e
      end

      expect(workflow.send(:should_retain_container?, true, error)).to be false
    end
  end

  describe "IssueDraftInvalid as known failure" do
    it "includes IssueDraftInvalid in KNOWN_FAILURE_TYPES" do
      expect(described_class::KNOWN_FAILURE_TYPES).to include("IssueDraftInvalid")
    end

    it "does not retain container for IssueDraftInvalid failure" do
      cause = Temporalio::Error::ApplicationError.new(
        "issue draft invalid", type: "IssueDraftInvalid", non_retryable: true
      )
      error = begin
        begin
          raise cause
        rescue
          raise Temporalio::Error::ActivityError.new(
            "activity failed",
            scheduled_event_id: 1, started_event_id: 2, identity: "",
            activity_type: "CreateGithubIssue", activity_id: "1",
            retry_state: Temporalio::Error::RetryState::NON_RETRYABLE_FAILURE
          )
        end
      rescue => e
        e
      end

      expect(workflow.send(:should_retain_container?, true, error)).to be false
    end
  end

  describe "#should_retain_container?" do
    let(:workflow) { described_class.new }

    def activity_error_with_cause(cause)
      activity_err = Temporalio::Error::ActivityError.new(
        "activity failed",
        scheduled_event_id: 1,
        started_event_id: 2,
        identity: "",
        activity_type: "PushBranch",
        activity_id: "1",
        retry_state: Temporalio::Error::RetryState::NON_RETRYABLE_FAILURE
      )
      begin
        begin
          raise cause
        rescue
          raise activity_err
        end
      rescue => e
        e
      end
    end

    it "returns true when agent succeeded and error is unknown" do
      cause = Temporalio::Error::ApplicationError.new("Push failed", type: "PushError")
      error = activity_error_with_cause(cause)

      expect(workflow.send(:should_retain_container?, true, error)).to be true
    end

    it "returns false when agent did not succeed and error is not post-run bookkeeping" do
      error = RuntimeError.new("something")

      expect(workflow.send(:should_retain_container?, false, error)).to be false
    end

    it "returns true when agent did not succeed but error is PostRunBookkeepingFailed" do
      cause = Temporalio::Error::ApplicationError.new(
        "Post-run check_for_changes failed",
        type: Activities::RunAgentActivity::POST_RUN_BOOKKEEPING_ERROR_TYPE,
        non_retryable: true
      )
      error = activity_error_with_cause(cause)

      expect(workflow.send(:should_retain_container?, false, error)).to be true
    end

    it "returns false when there is no workflow error" do
      expect(workflow.send(:should_retain_container?, true, nil)).to be false
    end

    it "returns false for CanceledError" do
      error = Temporalio::Error::CanceledError.new("cancelled")

      expect(workflow.send(:should_retain_container?, true, error)).to be false
    end

    it "returns false for known failure types" do
      described_class::KNOWN_FAILURE_TYPES.each do |type|
        cause = Temporalio::Error::ApplicationError.new("error", type: type)
        error = activity_error_with_cause(cause)

        expect(workflow.send(:should_retain_container?, true, error)).to be(false),
          "Expected false for known failure type #{type}"
      end
    end

    it "returns false for known failure types nested deeper in the cause chain" do
      # ActivityError -> RuntimeError(wrapper) -> ApplicationError(known type)
      # The known type is two levels deep in the cause chain from the ActivityError.
      app_error = Temporalio::Error::ApplicationError.new("exhausted", type: "AllProvidersExhausted")

      wrapper =
        begin
          begin
            raise app_error
          rescue
            raise RuntimeError, "wrapper"
          end
        rescue => e
          e
        end

      error = activity_error_with_cause(wrapper)

      expect(workflow.send(:should_retain_container?, true, error)).to be false
    end

    it "returns false for CanceledError wrapped in ActivityError" do
      cause = Temporalio::Error::CanceledError.new("cancelled")
      error = activity_error_with_cause(cause)

      expect(workflow.send(:should_retain_container?, true, error)).to be false
    end

    it "returns false for GithubClient::RateLimitError" do
      error = GithubClient::RateLimitError.new(Time.current + 3600)

      expect(workflow.send(:should_retain_container?, true, error)).to be false
    end

    it "returns false for GithubClient::AuthenticationError" do
      error = GithubClient::AuthenticationError.new("token expired")

      expect(workflow.send(:should_retain_container?, true, error)).to be false
    end

    it "returns false for GithubClient::RateLimitError wrapped as ApplicationError" do
      cause = Temporalio::Error::ApplicationError.new("rate limited", type: "GithubClient::RateLimitError")
      error = activity_error_with_cause(cause)

      expect(workflow.send(:should_retain_container?, true, error)).to be false
    end

    it "returns false for GithubClient::AuthenticationError wrapped as ApplicationError" do
      cause = Temporalio::Error::ApplicationError.new("token expired", type: "GithubClient::AuthenticationError")
      error = activity_error_with_cause(cause)

      expect(workflow.send(:should_retain_container?, true, error)).to be false
    end
  end

  describe "#unwrap_error_message" do
    let(:workflow) { described_class.new }

    def activity_error_with_cause(cause)
      activity_err = Temporalio::Error::ActivityError.new(
        "activity failed",
        scheduled_event_id: 1,
        started_event_id: 2,
        identity: "",
        activity_type: "PushBranch",
        activity_id: "1",
        retry_state: Temporalio::Error::RetryState::NON_RETRYABLE_FAILURE
      )
      begin
        begin
          raise cause
        rescue
          raise activity_err
        end
      rescue => e
        e
      end
    end

    it "extracts ApplicationError message from wrapped ActivityError" do
      cause = Temporalio::Error::ApplicationError.new("Push failed: rejected by remote", type: "PushError")
      error = activity_error_with_cause(cause)

      expect(workflow.send(:unwrap_error_message, error)).to eq("Push failed: rejected by remote")
    end

    it "returns the error message directly when no ApplicationError cause" do
      error = RuntimeError.new("something went wrong")

      expect(workflow.send(:unwrap_error_message, error)).to eq("something went wrong")
    end

    it "returns the error message when cause is not an ApplicationError" do
      outer = StandardError.new("outer error")
      begin
        begin
          raise RuntimeError, "inner error"
        rescue
          raise outer
        end
      rescue => e
        expect(workflow.send(:unwrap_error_message, e)).to eq("outer error")
      end
    end
  end

  describe "#stale_pull_request_error?" do
    let(:workflow) { described_class.new }

    def activity_error_with_cause(cause)
      activity_err = Temporalio::Error::ActivityError.new(
        "activity failed",
        scheduled_event_id: 1,
        started_event_id: 2,
        identity: "",
        activity_type: "CloneRepo",
        activity_id: "1",
        retry_state: Temporalio::Error::RetryState::NON_RETRYABLE_FAILURE
      )
      # Use Ruby's raise/rescue to set the real cause
      begin
        begin
          raise cause
        rescue
          raise activity_err
        end
      rescue => e
        e
      end
    end

    it "returns true for ActivityError wrapping StalePullRequest ApplicationError" do
      cause = Temporalio::Error::ApplicationError.new("stale", type: "StalePullRequest")
      error = activity_error_with_cause(cause)

      expect(workflow.send(:stale_pull_request_error?, error)).to be true
    end

    it "returns false for other ApplicationError types" do
      cause = Temporalio::Error::ApplicationError.new("conflict", type: "WorktreeConflict")
      error = activity_error_with_cause(cause)

      expect(workflow.send(:stale_pull_request_error?, error)).to be false
    end

    it "returns false for errors without a cause" do
      error = RuntimeError.new("something went wrong")
      expect(workflow.send(:stale_pull_request_error?, error)).to be false
    end
  end

  # @spec TEMPORAL-ORCHESTRATION-010
  # Reproduces the viamin/yupyup#9 failure mode (#4196): the startup
  # `CreateAgentRunActivity` rejects a queued `create_pr` run with a
  # non-retryable `IssueAwaitingInput`, Temporal fails the workflow, but
  # the AgentRun row stays `running` because the failure happened before
  # the workflow's main `begin`/`rescue` block. `StaleRunDetectorJob` then
  # repeatedly requeues the same blocked work, producing the
  # analyze/timeout loop.
  describe "startup activity failure bookkeeping" do
    let(:input) { { project_id: 1, issue_id: 1, agent_run_id: 42 } }

    before do
      allow(Rails.application.config.x).to receive(:agent_timeout).and_return(3600)
      allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, patched: true)
    end

    def stub_startup_create_agent_run_failure(error)
      allow(workflow).to receive(:run_activity) do |activity_class, input, **_opts|
        case activity_class.name
        when "Activities::CreateAgentRunActivity" then raise error
        when "Activities::MarkAgentRunFailedActivity"
          { recorded_input: input, agent_run_id: input[:agent_run_id] }
        when "Activities::RetainContainerActivity"
          { retained: false }
        when "Activities::CleanupContainerActivity",
          "Activities::CleanupServicesActivity",
          "Activities::CleanupWorktreeActivity",
          "Activities::CleanupMcpServersActivity",
          "Activities::EnqueueJanitorActivity"
          {}
        else
          raise "unexpected activity #{activity_class.name}"
        end
      end
    end

    # Mirror how Temporal wraps a raised ApplicationError when an activity
    # returns its failure to the workflow. The workflow test then asserts
    # the rescue block unwraps the ActivityError to surface the actionable
    # application message instead of the generic "Activity task failed".
    def build_activity_error_wrapping_application_error(message, type, cause_message)
      cause = Temporalio::Error::ApplicationError.new(cause_message, type: type, non_retryable: true)
      activity_err = Temporalio::Error::ActivityError.new(
        message,
        scheduled_event_id: 1,
        started_event_id: 2,
        identity: "",
        activity_type: "CreateAgentRun",
        activity_id: "1",
        retry_state: Temporalio::Error::RetryState::NON_RETRYABLE_FAILURE
      )
      begin
        begin
          raise cause
        rescue
          raise activity_err
        end
      rescue Temporalio::Error
      end
      activity_err
    end

    it "marks the run failed when startup CreateAgentRunActivity raises a non-retryable ApplicationError" do
      stub_startup_create_agent_run_failure(
        Temporalio::Error::ApplicationError.new(
          "Cannot start create_pr for issue #9 while it awaits clarifying answers",
          type: "IssueAwaitingInput",
          non_retryable: true
        )
      )

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ApplicationError) { |error|
        expect(error.type).to eq("IssueAwaitingInput")
      }

      expect(workflow).to have_received(:run_activity)
        .with(Activities::MarkAgentRunFailedActivity,
          hash_including(
            agent_run_id: 42,
            error: "Cannot start create_pr for issue #9 while it awaits clarifying answers"
          ),
          timeout: 30, task_queue: Paid.poll_task_queue, schedule_to_close_timeout: 120)
    end

    it "still runs the cleanup block when startup CreateAgentRunActivity fails" do
      stub_startup_create_agent_run_failure(
        Temporalio::Error::ApplicationError.new(
          "Cannot start create_pr for issue #9 while it awaits clarifying answers",
          type: "IssueAwaitingInput",
          non_retryable: true
        )
      )

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ApplicationError)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::EnqueueJanitorActivity, hash_including(agent_run_id: 42), any_args)
    end

    it "does not write a failed status when startup CreateAgentRunActivity raises CanceledError" do
      stub_startup_create_agent_run_failure(
        Temporalio::Error::CanceledError.new("workflow canceled")
      )

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::CanceledError)

      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::MarkAgentRunFailedActivity, any_args)
    end

    it "uses the unwrapped ApplicationError message rather than 'Activity task failed'" do
      activity_err = build_activity_error_wrapping_application_error(
        "Activity task failed", "IssueAwaitingInput",
        "Cannot start create_pr for issue #9 while it awaits clarifying answers"
      )
      stub_startup_create_agent_run_failure(activity_err)

      expect { workflow.execute(input) }.to raise_error(Temporalio::Error::ActivityError)

      expect(workflow).to have_received(:run_activity)
        .with(Activities::MarkAgentRunFailedActivity,
          hash_including(
            agent_run_id: 42,
            error: "Cannot start create_pr for issue #9 while it awaits clarifying answers"
          ),
          any_args)
    end
  end
end
