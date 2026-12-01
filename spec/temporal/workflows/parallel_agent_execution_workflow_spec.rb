# frozen_string_literal: true

require "rails_helper"

RSpec.describe Workflows::ParallelAgentExecutionWorkflow do
  let(:workflow) { described_class.new }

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

  describe "constants" do
    it "defines DEFAULT_TIMEOUT_SECONDS" do
      expect(described_class::DEFAULT_TIMEOUT_SECONDS).to eq(7200)
    end

    it "defines MAX_SUB_TASKS" do
      expect(described_class::MAX_SUB_TASKS).to eq(20)
    end

    it "does not define PROGRESS_POLL_INTERVAL (unused)" do
      expect(described_class.const_defined?(:PROGRESS_POLL_INTERVAL)).to be false
    end
  end

  describe "input validation" do
    before do
      stub_temporal_workflow
    end

    it "raises InvalidInput when project_id is missing" do
      expect {
        workflow.execute({ sub_tasks: [ { issue_id: 1 } ] })
      }.to raise_error(Temporalio::Error::ApplicationError, "project_id is required") do |error|
        expect(error.type).to eq("InvalidInput")
      end
    end

    it "raises InvalidInput when sub_tasks is empty" do
      expect {
        workflow.execute({ project_id: 1, sub_tasks: [] })
      }.to raise_error(Temporalio::Error::ApplicationError, "sub_tasks must not be empty") do |error|
        expect(error.type).to eq("InvalidInput")
      end
    end

    it "raises InvalidInput when sub_tasks exceeds maximum" do
      sub_tasks = Array.new(21) { |i| { issue_id: i } }

      expect {
        workflow.execute({ project_id: 1, sub_tasks: sub_tasks })
      }.to raise_error(Temporalio::Error::ApplicationError, /exceeds maximum/) do |error|
        expect(error.type).to eq("InvalidInput")
      end
    end

    it "raises InvalidInput when a sub_task is not a Hash" do
      expect {
        workflow.execute({ project_id: 1, sub_tasks: [ "not_a_hash" ] })
      }.to raise_error(Temporalio::Error::ApplicationError, "sub_tasks[0] must be a Hash") do |error|
        expect(error.type).to eq("InvalidInput")
      end
    end

    it "raises InvalidInput when a sub_task lacks both issue_id and custom_prompt" do
      expect {
        workflow.execute({ project_id: 1, sub_tasks: [ { agent_type: "claude_code" } ] })
      }.to raise_error(Temporalio::Error::ApplicationError, /must include at least one of/) do |error|
        expect(error.type).to eq("InvalidInput")
      end
    end

    it "raises InvalidInput when dependencies are not integer task indexes" do
      expect {
        workflow.execute({ project_id: 1, sub_tasks: [ { issue_id: 1, dependencies: [ "0" ] } ] })
      }.to raise_error(Temporalio::Error::ApplicationError, /dependencies must be an array of task indexes/) do |error|
        expect(error.type).to eq("InvalidInput")
      end
    end

    it "raises InvalidInput when dependencies reference unknown tasks" do
      expect {
        workflow.execute({ project_id: 1, sub_tasks: [ { issue_id: 1, task_index: 0, dependencies: [ 2 ] } ] })
      }.to raise_error(Temporalio::Error::ApplicationError, /unknown dependencies: 2/) do |error|
        expect(error.type).to eq("InvalidInput")
      end
    end

    it "accepts sub_task with only custom_prompt" do
      stub_full_capacity
      stub_successful_futures(count: 1)
      stub_no_conflicts
      allow(Temporalio::Workflow).to receive(:now).and_return(Time.now)

      result = workflow.execute({ project_id: 1, sub_tasks: [ { custom_prompt: "do something" } ] })
      expect(result[:success]).to be true
    end
  end

  describe "capacity check" do
    before { stub_temporal_workflow }

    it "returns no_capacity error when project has no capacity" do
      stub_no_capacity

      input = { project_id: 1, sub_tasks: [ { issue_id: 1 } ] }
      result = workflow.execute(input)

      expect(result[:success]).to be false
      expect(result[:error]).to eq("no_capacity")
    end

    it "propagates specific error from capacity check" do
      stub_no_capacity_with_error("project_not_found")

      input = { project_id: 1, sub_tasks: [ { issue_id: 1 } ] }
      result = workflow.execute(input)

      expect(result[:success]).to be false
      expect(result[:error]).to eq("project_not_found")
    end

    # @spec CONTAINER-RUNTIME-073
    it "checks capacity on the selected host" do
      stub_no_capacity

      workflow.execute(project_id: 1, container_host: "remote", sub_tasks: [ { issue_id: 1 } ])

      expect(workflow).to have_received(:run_activity).with(
        Activities::CheckProjectRunCapacityActivity,
        { project_id: 1, container_host: "remote" },
        timeout: 30
      )
    end
  end

  describe "parallel execution" do
    before do
      stub_temporal_workflow
      allow(Temporalio::Workflow).to receive(:now).and_return(Time.now)
    end

    it "launches child workflows and collects results" do
      stub_full_capacity
      stub_successful_futures(count: 2)
      stub_no_conflicts

      result = workflow.execute(two_task_input)

      expect(result[:success]).to be true
      expect(result[:total]).to eq(2)
      expect(result[:completed]).to eq(2)
      expect(result[:execution_summary]).to eq(
        batch_count: 1,
        batch_sizes: [ 2 ],
        max_parallelism_observed: 2
      )
    end

    # @spec CONTAINER-RUNTIME-073
    it "passes the selected host to agent child workflows" do
      stub_full_capacity
      stub_no_conflicts
      child_result = { success: true, agent_run_id: 42 }
      future = Struct.new(:done?, :failure?, :failure, :result, keyword_init: true)
        .new("done?": true, "failure?": false, failure: nil, result: child_result)
      all_done = Struct.new(:wait).new(nil)
      allow(Temporalio::Workflow::Future).to receive(:new) do |&block|
        block.call
        future
      end
      allow(Temporalio::Workflow::Future).to receive(:try_all_of).and_return(all_done)
      allow(Temporalio::Workflow).to receive(:execute_child_workflow).and_return(child_result)

      workflow.execute(project_id: 1, container_host: "remote", sub_tasks: [ { issue_id: 10 } ])

      expect(Temporalio::Workflow).to have_received(:execute_child_workflow).with(
        Workflows::AgentExecutionWorkflow,
        hash_including(project_id: 1, issue_id: 10, container_host: "remote"),
        anything
      )
    end

    it "reports failures from child workflows" do
      stub_full_capacity
      stub_mixed_futures
      stub_no_conflicts

      result = workflow.execute(two_task_input)

      expect(result[:success]).to be false
      expect(result[:completed]).to eq(1)
      expect(result[:failed]).to eq(1)
    end

    it "treats paused child workflows as incomplete failures" do
      stub_full_capacity
      paused = Struct.new(:done?, :failure?, :failure, :result, keyword_init: true)
        .new("done?": true, "failure?": false, failure: nil, result: { success: false, paused: true, agent_run_id: 42 })
      all_done = Struct.new(:wait).new(nil)
      allow(Temporalio::Workflow::Future).to receive_messages(new: paused, try_all_of: all_done)

      result = workflow.execute({ project_id: 1, sub_tasks: [ { issue_id: 10 } ] })

      expect(result[:success]).to be false
      expect(result[:completed]).to eq(0)
      expect(result[:failed]).to eq(1)
      expect(result[:results]).to contain_exactly(include(issue_id: 10, success: false, paused: true, agent_run_id: 42))
    end

    it "batches sub-tasks based on available slots" do
      capacity_call_count = stub_incremental_capacity
      stub_successful_futures(count: 3)
      stub_no_conflicts

      result = workflow.execute(three_task_input)

      expect(capacity_call_count.call).to eq(3)
      expect(result[:total]).to eq(3)
      expect(result[:execution_summary]).to eq(
        batch_count: 3,
        batch_sizes: [ 1, 1, 1 ],
        max_parallelism_observed: 1
      )
    end

    it "marks remaining tasks as no_capacity when capacity runs out" do
      stub_capacity_then_exhausted
      stub_successful_futures(count: 1)
      stub_no_conflicts

      result = workflow.execute(two_task_input)

      expect(result[:total]).to eq(2)
      successful = result[:results].count { |r| r[:success] }
      queued = result[:results].count { |r| r[:queued] }
      expect(successful).to eq(1)
      expect(queued).to eq(1)
    end

    it "accounts for dependents when capacity runs out before they can launch" do
      stub_capacity_then_exhausted
      stub_successful_futures(count: 1)
      stub_no_conflicts

      result = workflow.execute(project_id: 1, sub_tasks: linear_dependency_sub_tasks)

      expect(result[:results]).to include(
        include(issue_id: 20, task_index: 1, success: false, error: "no_capacity", queued: true),
        include(issue_id: 30, task_index: 2, success: false, error: "dependencies_failed", blocked_by: [ 1 ])
      )
    end

    it "respects shrinking available_slots between batches" do
      # First capacity check returns 2 slots, subsequent checks return 1.
      # With 3 tasks: batch 0 gets 2 tasks, batch 1 re-checks and gets 1 slot,
      # so batch 1 should only launch 1 task.
      stub_shrinking_capacity
      stub_successful_futures(count: 3)
      stub_no_conflicts

      result = workflow.execute(three_task_input)

      expect(result[:success]).to be true
      expect(result[:total]).to eq(3)
      expect(result[:completed]).to eq(3)
    end

    it "caps batch size when coordination policy sets max_batch_size" do
      stub_full_capacity
      stub_successful_futures(count: 3)
      stub_no_conflicts

      workflow.execute(
        three_task_input.merge(
          coordination_policy: {
            "parallel_execution" => { "max_batch_size" => 1 }
          }
        )
      )

      expect(Temporalio::Workflow::Future).to have_received(:try_all_of).exactly(3).times
    end

    it "waits to launch dependent tasks until prerequisites complete" do
      stub_full_capacity
      stub_successful_futures(count: 3)
      stub_no_conflicts

      workflow.execute(
        project_id: 1,
        sub_tasks: [
          { issue_id: 10, task_index: 0, dependencies: [], parallel_group: 0 },
          { issue_id: 20, task_index: 1, dependencies: [ 0 ], parallel_group: 1 },
          { issue_id: 30, task_index: 2, dependencies: [], parallel_group: 0 }
        ]
      )

      expect(Temporalio::Workflow::Future).to have_received(:try_all_of).twice
    end

    it "marks dependent tasks as blocked when a prerequisite fails" do
      stub_full_capacity
      stub_no_conflicts
      stub_dependency_failure_sequence

      result = workflow.execute(
        project_id: 1,
        sub_tasks: [
          { issue_id: 10, task_index: 0, dependencies: [] },
          { issue_id: 20, task_index: 1, dependencies: [ 0 ] }
        ]
      )

      expect(result[:success]).to be false
      expect(result[:failed]).to eq(2)
      expect(result[:results]).to include(
        include(issue_id: 20, task_index: 1, success: false, error: "dependencies_failed", blocked_by: [ 0 ])
      )
    end

    it "cancels remaining ready tasks when policy forbids continuing after a failure" do
      stub_incremental_capacity
      stub_dependency_failure_sequence
      stub_no_conflicts

      result = workflow.execute(
        three_task_input.merge(
          coordination_policy: {
            "parallel_execution" => { "cancel_remaining_on_failure" => true }
          }
        )
      )

      expect(result[:results]).to include(
        include(issue_id: 20, success: false, error: "cancelled_by_policy", queued: true),
        include(issue_id: 30, success: false, error: "cancelled_by_policy", queued: true)
      )
    end

    it "propagates dependency failures through transitive dependents" do
      stub_full_capacity
      stub_no_conflicts
      stub_dependency_failure_sequence

      result = workflow.execute(project_id: 1, sub_tasks: linear_dependency_sub_tasks)

      expect(result[:success]).to be false
      expect(result[:failed]).to eq(3)
      expect(result[:results]).to include(
        include(issue_id: 20, task_index: 1, success: false, error: "dependencies_failed", blocked_by: [ 0 ]),
        include(issue_id: 30, task_index: 2, success: false, error: "dependencies_failed", blocked_by: [ 1 ])
      )
    end

    it "marks remaining tasks as deadline_exceeded when overall timeout expires" do
      # Capacity returns 1 slot so tasks are batched one at a time
      stub_incremental_capacity
      stub_successful_futures(count: 3)
      stub_no_conflicts

      # Simulate time passing beyond the deadline after first batch completes
      now = Time.now
      call_count = 0
      allow(Temporalio::Workflow).to receive(:now) do
        call_count += 1
        # After several calls (first batch done), jump past the deadline
        call_count > 5 ? now + 100 : now
      end

      result = workflow.execute(
        project_id: 1,
        sub_tasks: [ { issue_id: 10 }, { issue_id: 20 }, { issue_id: 30 } ],
        timeout_seconds: 50
      )

      deadline_exceeded = result[:results].select { |r| r[:error] == "deadline_exceeded" }
      expect(deadline_exceeded).not_to be_empty
    end

    it "accounts for dependents when the deadline expires before they can launch" do
      stub_incremental_capacity
      stub_successful_futures(count: 3)
      stub_no_conflicts

      stub_deadline_expiring_after(call_threshold: 3)

      result = workflow.execute(project_id: 1, sub_tasks: linear_dependency_sub_tasks, timeout_seconds: 50)

      expect(result[:results]).to include(
        include(issue_id: 20, task_index: 1, success: false, error: "deadline_exceeded", queued: true),
        include(issue_id: 30, task_index: 2, success: false, error: "dependencies_failed", blocked_by: [ 1 ])
      )
    end

    it "includes conflict detection results with consistent schema" do
      stub_full_capacity
      stub_successful_futures(count: 2)
      stub_no_conflicts

      result = workflow.execute(two_task_input)

      conflicts = result[:conflicts]
      expect(conflicts).to be_a(Hash)
      expect(conflicts[:has_conflicts]).to be false
      expect(conflicts[:detection_failed]).to be false
      expect(conflicts[:requires_manual_review]).to be false
      expect(conflicts[:resolution]).to be_nil
    end

    it "detects conflicts between successful runs with consistent schema" do
      stub_full_capacity
      stub_successful_futures(count: 2)
      stub_conflict_detected_and_unresolved

      result = workflow.execute(two_task_input)

      conflicts = result[:conflicts]
      expect(conflicts[:has_conflicts]).to be true
      expect(conflicts[:detection_failed]).to be false
      expect(conflicts[:requires_manual_review]).to be true
      expect(conflicts[:resolution][:requires_manual_review]).to be true
    end

    it "attempts resolution when detection partially failed but found conflicts" do
      stub_full_capacity
      stub_successful_futures(count: 2)
      stub_partial_detection_failure_with_conflicts

      result = workflow.execute(two_task_input)

      conflicts = result[:conflicts]
      expect(conflicts[:has_conflicts]).to be true
      expect(conflicts[:detection_failed]).to be true
      expect(conflicts[:resolution]).not_to be_nil
      expect(conflicts[:requires_manual_review]).to be true
    end

    it "skips resolution when detection failed with no conflict data" do
      stub_full_capacity
      stub_successful_futures(count: 2)
      stub_total_detection_failure

      result = workflow.execute(two_task_input)

      conflicts = result[:conflicts]
      expect(conflicts[:has_conflicts]).to be true
      expect(conflicts[:detection_failed]).to be true
      expect(conflicts[:resolution]).to be_nil
    end

    it "returns project_id in no_conflicts_result when fewer than 2 successful runs" do
      stub_full_capacity
      stub_mixed_futures
      stub_no_conflicts

      result = workflow.execute(two_task_input)

      expect(result[:conflicts][:project_id]).to eq(1)
      expect(result[:conflicts][:total_runs_checked]).to eq(1)
    end
  end

  describe "PR aggregation patch guard" do
    before do
      stub_temporal_workflow
      allow(Temporalio::Workflow).to receive(:now).and_return(Time.now)
      stub_no_conflicts
    end

    it "skips aggregation for new histories even when aggregate_pr is true" do
      stub_full_capacity
      stub_successful_futures(count: 2)

      result = workflow.execute(two_task_input.merge(aggregate_pr: true))

      expect(result[:aggregated_pr]).to be_nil
    end

    it "replays legacy histories through the aggregation branch before the guard" do
      stub_full_capacity
      stub_successful_futures(count: 2)
      stub_legacy_pr_aggregation(
        aggregate_result: {
          feature_branch: "feature/aggregated-test",
          merged_branches: [ "branch-1", "branch-2" ],
          failed_merges: []
        },
        pr_result: {
          pull_request_url: "https://github.com/test/repo/pull/99",
          pull_request_number: 99
        }
      )

      result = workflow.execute(two_task_input.merge(aggregate_pr: true))

      expect(result[:aggregated_pr]).to eq(
        pull_request_url: "https://github.com/test/repo/pull/99",
        pull_request_number: 99
      )
    end

    it "honors pr_aggregation_enabled from the capacity payload on legacy histories without explicit aggregate_pr" do
      allow(workflow).to receive(:run_activity)
        .with(Activities::CheckProjectRunCapacityActivity, anything, timeout: 30)
        .and_return(full_capacity_result.merge(pr_aggregation_enabled: true))
      stub_successful_futures(count: 2)
      stub_legacy_pr_aggregation(
        aggregate_result: {
          feature_branch: "feature/aggregated-test",
          merged_branches: [ "branch-1", "branch-2" ],
          failed_merges: []
        },
        pr_result: {
          pull_request_url: "https://github.com/test/repo/pull/100",
          pull_request_number: 100
        }
      )

      result = workflow.execute(two_task_input)

      expect(result[:aggregated_pr]).to eq(
        pull_request_url: "https://github.com/test/repo/pull/100",
        pull_request_number: 100
      )
    end

    it "skips aggregation when no sub-tasks succeeded on legacy histories" do
      stub_full_capacity
      stub_all_failing_futures

      result = workflow.execute(two_task_input.merge(aggregate_pr: true))

      expect(result[:aggregated_pr]).to be_nil
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::AggregateBranchesActivity, anything, timeout: 120, heartbeat_timeout: described_class::DEFAULT_HEARTBEAT_TIMEOUT)
    end

    it "skips PR creation when no branches were merged on legacy histories" do
      stub_full_capacity
      stub_successful_futures(count: 2)
      stub_legacy_pr_aggregation(
        aggregate_result: {
          feature_branch: "feature/aggregated-empty",
          merged_branches: [],
          failed_merges: [ "branch-1", "branch-2" ]
        },
        pr_result: nil
      )

      result = workflow.execute(two_task_input.merge(aggregate_pr: true))

      expect(result[:aggregated_pr]).to be_nil
      expect(workflow).not_to have_received(:run_activity)
        .with(Activities::CreateAggregatedPullRequestActivity, anything, timeout: 60)
    end

    it "returns nil and preserves success when aggregation fails on legacy histories" do
      stub_full_capacity
      stub_successful_futures(count: 2)
      allow(Temporalio::Workflow).to receive(:patched) do |guard_name|
        next false if guard_name == "parallel-agent-execution-remove-pr-aggregation-v1"

        true
      end
      allow(workflow).to receive(:run_activity)
        .with(Activities::AggregateBranchesActivity, anything, timeout: 120, heartbeat_timeout: described_class::DEFAULT_HEARTBEAT_TIMEOUT)
        .and_raise(StandardError, "GitHub API error")

      result = workflow.execute(two_task_input.merge(aggregate_pr: true))

      expect(result[:aggregated_pr]).to be_nil
      expect(result[:success]).to be true
    end

    it "re-raises cancellation errors during aggregation on legacy histories" do
      stub_full_capacity
      stub_successful_futures(count: 2)
      allow(Temporalio::Workflow).to receive(:patched) do |guard_name|
        next false if guard_name == "parallel-agent-execution-remove-pr-aggregation-v1"

        true
      end
      allow(workflow).to receive(:run_activity)
        .with(Activities::AggregateBranchesActivity, anything, timeout: 120, heartbeat_timeout: described_class::DEFAULT_HEARTBEAT_TIMEOUT)
        .and_raise(Temporalio::Error::CanceledError, "workflow cancelled")

      expect {
        workflow.execute(two_task_input.merge(aggregate_pr: true))
      }.to raise_error(Temporalio::Error::CanceledError)
    end
  end

  private

  def stub_temporal_workflow
    workflow_info = Struct.new(:workflow_id).new("test-parallel-wf")
    allow(Temporalio::Workflow).to receive_messages(logger: Rails.logger, info: workflow_info, patched: true)
  end

  def stub_no_conflicts
    allow(workflow).to receive(:run_activity)
      .with(Activities::DetectConflictsActivity, anything, timeout: 120, heartbeat_timeout: described_class::DEFAULT_HEARTBEAT_TIMEOUT) do |_, input, timeout:, heartbeat_timeout: _heartbeat_timeout|
        {
          project_id: input.is_a?(Hash) ? input[:project_id] : nil,
          has_conflicts: false,
          conflicting_pairs: [],
          files_by_run: [],
          total_runs_checked: input.is_a?(Hash) ? Array(input[:agent_run_ids]).size : 0,
          detection_failed: false,
          failed_run_ids: [],
          requires_manual_review: false,
          resolution: nil,
          error: nil
        }
      end
  end

  def stub_conflict_detected_and_unresolved
    detection = {
      has_conflicts: true,
      conflicting_pairs: [ { runs: [ 42, 43 ], files: [ "src/app.rb" ] } ],
      files_by_run: [ { agent_run_id: 42, files: [ "src/app.rb" ] }, { agent_run_id: 43, files: [ "src/app.rb" ] } ], total_runs_checked: 2,
      detection_failed: false, failed_run_ids: [], requires_manual_review: false
    }
    resolution = {
      resolved: false, strategy: :auto_rebase,
      resolutions: [ { runs: [ 42, 43 ], files: [ "src/app.rb" ], resolved: false, action: :manual } ],
      requires_manual_review: true
    }
    allow(workflow).to receive(:run_activity)
      .with(Activities::DetectConflictsActivity, anything, timeout: 120, heartbeat_timeout: described_class::DEFAULT_HEARTBEAT_TIMEOUT).and_return(detection)
    allow(workflow).to receive(:run_activity)
      .with(Activities::ResolveConflictsActivity, anything, timeout: 300, heartbeat_timeout: described_class::DEFAULT_HEARTBEAT_TIMEOUT).and_return(resolution)
  end

  def stub_no_capacity
    allow(workflow).to receive(:run_activity)
      .with(Activities::CheckProjectRunCapacityActivity, anything, timeout: 30)
      .and_return(has_capacity: false, available_slots: 0, project_active_count: 3, max_parallel_per_project: 3)
  end

  def stub_no_capacity_with_error(error)
    allow(workflow).to receive(:run_activity)
      .with(Activities::CheckProjectRunCapacityActivity, anything, timeout: 30)
      .and_return(has_capacity: false, available_slots: 0, error: error)
  end

  def full_capacity_result
    {
      has_capacity: true, available_slots: 5, project_active_count: 0,
      max_parallel_per_project: 5, user_active_count: 0, max_concurrent_runs: 10
    }
  end

  def stub_full_capacity
    allow(workflow).to receive(:run_activity)
      .with(Activities::CheckProjectRunCapacityActivity, anything, timeout: 30)
      .and_return(full_capacity_result)
  end

  def stub_legacy_pr_aggregation(aggregate_result:, pr_result:)
    allow(Temporalio::Workflow).to receive(:patched) do |guard_name|
      next false if guard_name == "parallel-agent-execution-remove-pr-aggregation-v1"

      true
    end

    allow(workflow).to receive(:run_activity)
      .with(Activities::AggregateBranchesActivity, anything, timeout: 120, heartbeat_timeout: described_class::DEFAULT_HEARTBEAT_TIMEOUT)
      .and_return(aggregate_result)
    allow(workflow).to receive(:run_activity)
      .with(Activities::CreateAggregatedPullRequestActivity, anything, timeout: 60)
      .and_return(pr_result)
  end

  def stub_successful_futures(count:)
    raise ArgumentError, "count must be positive" unless count.positive?

    index = 0
    future_class = Struct.new(:done?, :failure?, :failure, :result, keyword_init: true)
    all_done = Struct.new(:wait).new(nil)
    allow(Temporalio::Workflow::Future).to receive(:new) do
      agent_run_id = 42 + index
      index += 1
      future_class.new("done?": true, "failure?": false, failure: nil, result: { success: true, agent_run_id: agent_run_id })
    end
    allow(Temporalio::Workflow::Future).to receive(:try_all_of).and_return(all_done)
  end

  def stub_mixed_futures
    success = Struct.new(:done?, :failure?, :failure, :result, keyword_init: true)
      .new("done?": true, "failure?": false, failure: nil, result: { success: true, agent_run_id: 42 })
    error = StandardError.new("Agent execution failed")
    failure = Struct.new(:done?, :failure?, :failure, :result, keyword_init: true)
      .new("done?": true, "failure?": true, failure: error, result: nil)

    index = 0
    allow(Temporalio::Workflow::Future).to receive(:new) do
      index += 1
      index == 1 ? success : failure
    end

    all_done = Struct.new(:wait).new(nil)
    allow(Temporalio::Workflow::Future).to receive(:try_all_of).and_return(all_done)
  end

  def stub_all_failing_futures
    error = StandardError.new("Agent execution failed")
    failure = Struct.new(:done?, :failure?, :failure, :result, keyword_init: true)
      .new("done?": true, "failure?": true, failure: error, result: nil)
    all_done = Struct.new(:wait).new(nil)

    allow(Temporalio::Workflow::Future).to receive_messages(new: failure, try_all_of: all_done)
  end

  def stub_dependency_failure_sequence
    error = StandardError.new("Agent execution failed")
    failure = Struct.new(:done?, :failure?, :failure, :result, keyword_init: true)
      .new("done?": true, "failure?": true, failure: error, result: nil)
    success = Struct.new(:done?, :failure?, :failure, :result, keyword_init: true)
      .new("done?": true, "failure?": false, failure: nil, result: { success: true, agent_run_id: 43 })
    all_done = Struct.new(:wait).new(nil)

    index = 0
    allow(Temporalio::Workflow::Future).to receive(:new) do
      index += 1
      index == 1 ? failure : success
    end
    allow(Temporalio::Workflow::Future).to receive(:try_all_of).and_return(all_done)
  end

  def stub_incremental_capacity
    call_count = 0
    allow(workflow).to receive(:run_activity)
      .with(Activities::CheckProjectRunCapacityActivity, anything, timeout: 30) do
        call_count += 1
        {
          has_capacity: true, available_slots: 1,
          project_active_count: call_count - 1, max_parallel_per_project: 3,
          user_active_count: call_count - 1, max_concurrent_runs: 10
        }
      end

    -> { call_count }
  end

  def stub_deadline_expiring_after(call_threshold:)
    now = Time.now
    call_count = 0

    allow(Temporalio::Workflow).to receive(:now) do
      call_count += 1
      call_count > call_threshold ? now + 100 : now
    end
  end

  def linear_dependency_sub_tasks
    [
      { issue_id: 10, task_index: 0, dependencies: [] },
      { issue_id: 20, task_index: 1, dependencies: [ 0 ] },
      { issue_id: 30, task_index: 2, dependencies: [ 1 ] }
    ]
  end

  def stub_shrinking_capacity
    call_count = 0
    allow(workflow).to receive(:run_activity)
      .with(Activities::CheckProjectRunCapacityActivity, anything, timeout: 30) do
        call_count += 1
        if call_count == 1
          full_capacity_result.merge(available_slots: 2)
        else
          { has_capacity: true, available_slots: 1,
            project_active_count: 2, max_parallel_per_project: 3,
            user_active_count: 2, max_concurrent_runs: 10 }
        end
      end
  end

  def stub_capacity_then_exhausted
    call_count = 0
    allow(workflow).to receive(:run_activity)
      .with(Activities::CheckProjectRunCapacityActivity, anything, timeout: 30) do
        call_count += 1
        if call_count == 1
          full_capacity_result.merge(available_slots: 1)
        else
          { has_capacity: false, available_slots: 0, project_active_count: 3,
            max_parallel_per_project: 3, user_active_count: 3, max_concurrent_runs: 10 }
        end
      end
  end

  def stub_partial_detection_failure_with_conflicts
    detection = {
      has_conflicts: true,
      conflicting_pairs: [ { runs: [ 42, 43 ], files: [ "src/app.rb" ] } ],
      files_by_run: [ { agent_run_id: 42, files: [ "src/app.rb" ] }, { agent_run_id: 43, files: [ "src/app.rb" ] } ],
      total_runs_checked: 2,
      detection_failed: true, failed_run_ids: [ 44 ], requires_manual_review: true
    }
    resolution = {
      resolved: false, strategy: :auto_rebase,
      resolutions: [ { runs: [ 42, 43 ], files: [ "src/app.rb" ], resolved: false, action: :manual } ],
      requires_manual_review: true
    }
    allow(workflow).to receive(:run_activity)
      .with(Activities::DetectConflictsActivity, anything, timeout: 120, heartbeat_timeout: described_class::DEFAULT_HEARTBEAT_TIMEOUT).and_return(detection)
    allow(workflow).to receive(:run_activity)
      .with(Activities::ResolveConflictsActivity, anything, timeout: 300, heartbeat_timeout: described_class::DEFAULT_HEARTBEAT_TIMEOUT).and_return(resolution)
  end

  def stub_total_detection_failure
    detection = {
      has_conflicts: true, conflicting_pairs: [], files_by_run: [], total_runs_checked: 2,
      detection_failed: true, failed_run_ids: [ 42, 43 ], requires_manual_review: true
    }
    allow(workflow).to receive(:run_activity)
      .with(Activities::DetectConflictsActivity, anything, timeout: 120, heartbeat_timeout: described_class::DEFAULT_HEARTBEAT_TIMEOUT).and_return(detection)
  end

  def two_task_input
    { project_id: 1, sub_tasks: [ { issue_id: 10 }, { issue_id: 20 } ] }
  end

  def three_task_input
    { project_id: 1, sub_tasks: [ { issue_id: 10 }, { issue_id: 20 }, { issue_id: 30 } ] }
  end
end
