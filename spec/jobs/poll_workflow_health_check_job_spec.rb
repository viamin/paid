# frozen_string_literal: true

require "rails_helper"
require "temporalio/client"

RSpec.describe PollWorkflowHealthCheckJob do # @spec TEMPORAL-ORCHESTRATION-001
  let(:temporal_client) { instance_double(Temporalio::Client) }
  let(:pending_activities) { [] }
  let(:raw_description) do
    Temporalio::Api::WorkflowService::V1::DescribeWorkflowExecutionResponse.new(pending_activities:)
  end

  around do |example|
    active_project_ids = Project.active.pluck(:id)
    Project.update_all(active: false)

    example.run
  ensure
    Project.where(id: active_project_ids).update_all(active: true)
  end

  before do
    allow(Paid).to receive_messages(temporal_client: temporal_client, poll_task_queue: "paid-poll-tasks")
    allow(temporal_client).to receive(:start_workflow)
  end

  describe "#perform" do
    let(:job) { described_class.new }

    it "restarts workflows that are not running" do
      project = create(:project)
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::FAILED) # rubocop:disable RSpec/VerifiedDoubles

      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:describe).and_return(desc)
      allow(workflow_handle).to receive(:terminate)

      described_class.perform_now

      expect(workflow_handle).to have_received(:terminate)
      expect(temporal_client).to have_received(:start_workflow).with(
        Workflows::GitHubPollWorkflow,
        { project_id: project.id },
        id: "github-poll-#{project.id}",
        task_queue: "paid-poll-tasks"
      ).at_least(:once)
    end

    it "skips workflows that are running and fresh" do
      create(:project, last_polled_at: 1.minute.ago)
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::RUNNING, raw_description:) # rubocop:disable RSpec/VerifiedDoubles

      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:describe).and_return(desc)
      allow(workflow_handle).to receive(:terminate)

      described_class.perform_now

      expect(workflow_handle).not_to have_received(:terminate)
    end

    it "skips running workflows with nil last_polled_at (first poll not yet completed)" do
      create(:project, last_polled_at: nil)
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::RUNNING, raw_description:) # rubocop:disable RSpec/VerifiedDoubles

      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:describe).and_return(desc)
      allow(workflow_handle).to receive(:terminate)

      described_class.perform_now

      expect(workflow_handle).not_to have_received(:terminate)
    end

    context "with stale step progress and activity heartbeats" do
      let(:heartbeat_at) { 30.seconds.ago }
      let(:pending_activities) do
        [ Temporalio::Api::Workflow::V1::PendingActivityInfo.new(
          last_heartbeat_time: Google::Protobuf::Timestamp.from_time(heartbeat_at)
        ) ]
      end

      let(:workflow_handle) do
        double("workflow_handle", describe: double("description", # rubocop:disable RSpec/VerifiedDoubles
          status: Temporalio::Client::WorkflowExecutionStatus::RUNNING, raw_description:), terminate: nil)
      end

      before do
        allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
        create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
      end

      # @spec TEMPORAL-ORCHESTRATION-026
      it "preserves the running workflow while Temporal observes fresh heartbeats" do
        described_class.perform_now

        expect(workflow_handle).not_to have_received(:terminate)
      end

      context "when the heartbeat is stale too" do
        let(:heartbeat_at) { 10.minutes.ago }

        # @spec TEMPORAL-ORCHESTRATION-026
        it "still restarts the stale workflow" do
          described_class.perform_now

          expect(workflow_handle).to have_received(:terminate)
        end
      end
    end

    it "restarts stale RUNNING workflows" do
      project = create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::RUNNING, raw_description:) # rubocop:disable RSpec/VerifiedDoubles

      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:describe).and_return(desc)
      allow(workflow_handle).to receive(:terminate)
      allow(WorkflowState).to receive(:record_polling_status)

      described_class.perform_now

      expect(WorkflowState).to have_received(:record_polling_status).with(
        project, hash_including(status: "running", restart_reason: /health check: stale RUNNING/)
      ).at_least(:once)
      expect(workflow_handle).to have_received(:terminate)
      expect(temporal_client).to have_received(:start_workflow).with(
        Workflows::GitHubPollWorkflow,
        { project_id: project.id },
        id: "github-poll-#{project.id}",
        task_queue: "paid-poll-tasks"
      ).at_least(:once)
    end

    it "records stale restart context before attempting the restart" do
      project = create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
      WorkflowState.record_polling_status(project, status: "running")
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::RUNNING, raw_description:) # rubocop:disable RSpec/VerifiedDoubles

      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:describe).and_return(desc)
      allow(workflow_handle).to receive(:terminate)
      allow(temporal_client).to receive(:start_workflow).and_raise(StandardError, "restart failed")

      expect { described_class.perform_now }.not_to raise_error

      workflow_state = WorkflowState.find_by!(temporal_workflow_id: "github-poll-#{project.id}")
      expect(workflow_state.status).to eq("running")
      expect(workflow_state.restart_reason).to include('health check: stale RUNNING')
    end

    it "uses per-project poll interval for staleness threshold" do
      # Project with a long poll interval (600s) — last_polled_at 10 min ago is NOT stale
      create(:project, poll_interval_seconds: 600, last_polled_at: 10.minutes.ago)
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::RUNNING, raw_description:) # rubocop:disable RSpec/VerifiedDoubles

      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:describe).and_return(desc)
      allow(workflow_handle).to receive(:terminate)

      described_class.perform_now

      expect(workflow_handle).not_to have_received(:terminate)
    end

    it "does not restart workflow if last_polled_at becomes fresh after reload" do
      project = create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::RUNNING, raw_description:) # rubocop:disable RSpec/VerifiedDoubles

      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:describe).and_return(desc)
      allow(workflow_handle).to receive(:terminate)

      # Simulate a concurrent successful poll updating last_polled_at between check and reload
      allow_any_instance_of(Project).to receive(:reload).and_wrap_original do |method, *args| # rubocop:disable RSpec/AnyInstance
        project.update_column(:last_polled_at, Time.current)
        method.call(*args)
      end

      described_class.perform_now

      expect(workflow_handle).not_to have_received(:terminate)
    end

    it "restarts terminated workflows" do
      project = create(:project)
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::TERMINATED) # rubocop:disable RSpec/VerifiedDoubles

      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:describe).and_return(desc)
      allow(workflow_handle).to receive(:terminate)

      described_class.perform_now

      expect(workflow_handle).to have_received(:terminate)
      expect(temporal_client).to have_received(:start_workflow).with(
        Workflows::GitHubPollWorkflow,
        { project_id: project.id },
        id: "github-poll-#{project.id}",
        task_queue: "paid-poll-tasks"
      ).at_least(:once)
    end

    it "restarts timed out workflows" do
      project = create(:project)
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::TIMED_OUT) # rubocop:disable RSpec/VerifiedDoubles

      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:describe).and_return(desc)
      allow(workflow_handle).to receive(:terminate)

      described_class.perform_now

      expect(workflow_handle).to have_received(:terminate)
      expect(temporal_client).to have_received(:start_workflow).with(
        Workflows::GitHubPollWorkflow,
        { project_id: project.id },
        id: "github-poll-#{project.id}",
        task_queue: "paid-poll-tasks"
      ).at_least(:once)
    end

    it "restarts completed workflows (poll workflows should never complete naturally)" do
      project = create(:project)
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::COMPLETED) # rubocop:disable RSpec/VerifiedDoubles

      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:describe).and_return(desc)
      allow(workflow_handle).to receive(:terminate)

      described_class.perform_now

      expect(workflow_handle).to have_received(:terminate)
      expect(temporal_client).to have_received(:start_workflow).with(
        Workflows::GitHubPollWorkflow,
        { project_id: project.id },
        id: "github-poll-#{project.id}",
        task_queue: "paid-poll-tasks"
      ).at_least(:once)
    end

    it "skips canceled workflows" do
      create(:project)
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::CANCELED) # rubocop:disable RSpec/VerifiedDoubles

      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:describe).and_return(desc)
      allow(workflow_handle).to receive(:terminate)

      described_class.perform_now

      expect(workflow_handle).not_to have_received(:terminate)
    end

    it "skips inactive projects" do
      create(:project, :inactive)

      described_class.perform_now

      expect(temporal_client).not_to have_received(:start_workflow)
    end

    it "does nothing when no projects have polling enabled" do
      Project.update_all(poll_interval_seconds: 0)

      described_class.perform_now

      expect(temporal_client).not_to have_received(:start_workflow)
    end

    it "handles errors per-project without stopping the whole run" do
      create(:project)
      project2 = create(:project)
      stub_workflow_handle_with_first_call_error

      expect { described_class.perform_now }.not_to raise_error

      expect(temporal_client).to have_received(:start_workflow).with(
        Workflows::GitHubPollWorkflow,
        { project_id: project2.id },
        id: "github-poll-#{project2.id}",
        task_queue: "paid-poll-tasks"
      ).at_least(:once)
    end

    it "does not count a failed restart as restarted" do
      project = create(:project)
      allow(ProjectWorkflowManager).to receive_messages(
        workflow_status: { status: Temporalio::Client::WorkflowExecutionStatus::FAILED, running: false },
        restart_polling: false
      )

      expect(job.send(:check_and_heal, project)).to be(false)
      expect(ProjectWorkflowManager).to have_received(:restart_polling)
        .with(project, reason: "health check: was #{Temporalio::Client::WorkflowExecutionStatus::FAILED}")
    end

    # @spec TEMPORAL-ORCHESTRATION-037
    it "records a verified stalled poll worker with its bounded recovery" do
      create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", # rubocop:disable RSpec/VerifiedDoubles
        status: Temporalio::Client::WorkflowExecutionStatus::RUNNING, raw_description:)
      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:describe).and_return(desc)
      allow(workflow_handle).to receive(:terminate)
      WorkerReadinessObservation.record!(role: "poll", pid: 4242, ready_at: 1.hour.ago,
        heartbeat_at: 30.seconds.ago, revision: "0" * 40, deployment_revision: "0" * 40,
        environment: Rails.env)
      allow(Rails.logger).to receive(:warn)

      described_class.perform_now

      expect(Rails.logger).to have_received(:warn).with(hash_including(
        message: "temporal_worker.poll_progress_classified", state: :stalled,
        recovery_role: "poll", recovery_action: :admission_aware_restart,
        recovery_attempt_limit: 1, recovery_target_pids: [ 4242 ]
      ))
    end
  end

  private

  def stub_workflow_handle_with_first_call_error
    call_count = 0
    allow(temporal_client).to receive(:workflow_handle) do
      call_count += 1
      raise StandardError, "connection error" if call_count == 1
      wh = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::FAILED) # rubocop:disable RSpec/VerifiedDoubles
      allow(wh).to receive(:describe).and_return(desc)
      allow(wh).to receive(:terminate)
      wh
    end
  end
end
