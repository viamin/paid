# frozen_string_literal: true

require "rails_helper"
require "temporalio/client"

RSpec.describe ProjectWorkflowManager do
  let(:temporal_client) { instance_double(Temporalio::Client) }
  let(:raw_description) { Temporalio::Api::WorkflowService::V1::DescribeWorkflowExecutionResponse.new }
  let(:project) { create(:project) }

  before do
    allow(Paid).to receive_messages(temporal_client: temporal_client, poll_task_queue: "paid-poll-tasks")
    allow(temporal_client).to receive(:start_workflow)
  end


  describe ".start_polling" do
    it "starts a GitHubPollWorkflow" do
      result = described_class.start_polling(project)

      expect(temporal_client).to have_received(:start_workflow).with(
        Workflows::GitHubPollWorkflow,
        { project_id: project.id },
        id: "github-poll-#{project.id}",
        task_queue: "paid-poll-tasks"
      ).at_least(:once)
      expect(result).to be(true)
    end

    it "handles already-started workflow gracefully" do
      allow(temporal_client).to receive(:start_workflow).and_raise(
        Temporalio::Error::WorkflowAlreadyStartedError.new(
          workflow_id: "github-poll-#{project.id}",
          workflow_type: "GitHubPollWorkflow",
          run_id: "test-run-id"
        )
      )

      expect(described_class.start_polling(project)).to be(false)
    end

    it "re-raises already-started workflow conflicts when requested" do
      allow(temporal_client).to receive(:start_workflow).and_raise(
        Temporalio::Error::WorkflowAlreadyStartedError.new(
          workflow_id: "github-poll-#{project.id}",
          workflow_type: "GitHubPollWorkflow",
          run_id: "test-run-id"
        )
      )

      expect do
        described_class.start_polling(project, raise_on_conflict: true)
      end.to raise_error(Temporalio::Error::WorkflowAlreadyStartedError)
    end
  end

  describe ".stop_polling" do
    let(:workflow_handle) { double("workflow_handle") } # rubocop:disable RSpec/VerifiedDoubles

    it "cancels the polling workflow" do
      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:cancel)

      described_class.stop_polling(project)

      expect(temporal_client).to have_received(:workflow_handle).with("github-poll-#{project.id}")
      expect(workflow_handle).to have_received(:cancel)
    end

    it "handles missing workflow gracefully" do
      allow(temporal_client).to receive(:workflow_handle).and_raise(
        Temporalio::Error::RPCError.new(
          "workflow not found",
          code: Temporalio::Error::RPCError::Code::NOT_FOUND,
          raw_grpc_status: nil
        )
      )

      expect { described_class.stop_polling(project) }.not_to raise_error
    end
  end

  describe ".workflow_status" do
    let(:workflow_handle) { double("workflow_handle") } # rubocop:disable RSpec/VerifiedDoubles

    before do
      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
    end

    it "returns running status for a running workflow" do
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::RUNNING, raw_description:) # rubocop:disable RSpec/VerifiedDoubles
      allow(workflow_handle).to receive(:describe).and_return(desc)

      result = described_class.workflow_status(project)

      expect(result[:running]).to be true
      expect(result[:status]).to eq(Temporalio::Client::WorkflowExecutionStatus::RUNNING)
    end

    # @spec TEMPORAL-ORCHESTRATION-026
    it "reports the latest server-observed activity heartbeat" do
      heartbeat_at = Time.current.change(usec: 0)
      raw_description.pending_activities << Temporalio::Api::Workflow::V1::PendingActivityInfo.new
      raw_description.pending_activities << Temporalio::Api::Workflow::V1::PendingActivityInfo.new(
        last_heartbeat_time: Google::Protobuf::Timestamp.from_time(heartbeat_at - 5.minutes)
      )
      raw_description.pending_activities << Temporalio::Api::Workflow::V1::PendingActivityInfo.new(
        last_heartbeat_time: Google::Protobuf::Timestamp.from_time(heartbeat_at)
      )
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::RUNNING, raw_description:) # rubocop:disable RSpec/VerifiedDoubles
      allow(workflow_handle).to receive(:describe).and_return(desc)

      expect(described_class.workflow_status(project)[:last_activity_heartbeat_at]).to eq(heartbeat_at)
    end

    # @spec TEMPORAL-ORCHESTRATION-026
    it "reports the latest time the workflow scheduled a pending activity" do
      scheduled_at = Time.current.change(usec: 0)
      raw_description.pending_activities << Temporalio::Api::Workflow::V1::PendingActivityInfo.new(
        scheduled_time: Google::Protobuf::Timestamp.from_time(scheduled_at - 5.minutes)
      )
      raw_description.pending_activities << Temporalio::Api::Workflow::V1::PendingActivityInfo.new(
        scheduled_time: Google::Protobuf::Timestamp.from_time(scheduled_at)
      )
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::RUNNING, raw_description:) # rubocop:disable RSpec/VerifiedDoubles
      allow(workflow_handle).to receive(:describe).and_return(desc)

      expect(described_class.workflow_status(project)[:last_activity_scheduled_at]).to eq(scheduled_at)
    end

    # @spec TEMPORAL-ORCHESTRATION-026
    it "reports when the current run started" do
      started_at = Time.current.change(usec: 0)
      raw_description.workflow_execution_info = Temporalio::Api::Workflow::V1::WorkflowExecutionInfo.new(
        start_time: Google::Protobuf::Timestamp.from_time(started_at)
      )
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::RUNNING, raw_description:) # rubocop:disable RSpec/VerifiedDoubles
      allow(workflow_handle).to receive(:describe).and_return(desc)

      expect(described_class.workflow_status(project)[:started_at]).to eq(started_at)
    end

    it "returns not running for a failed workflow" do
      desc = double("description", status: Temporalio::Client::WorkflowExecutionStatus::FAILED) # rubocop:disable RSpec/VerifiedDoubles
      allow(workflow_handle).to receive(:describe).and_return(desc)

      result = described_class.workflow_status(project)

      expect(result[:running]).to be false
      expect(result[:status]).to eq(Temporalio::Client::WorkflowExecutionStatus::FAILED)
    end

    it "returns not_found when workflow does not exist" do
      allow(temporal_client).to receive(:workflow_handle).and_raise(
        Temporalio::Error::RPCError.new(
          "workflow not found",
          code: Temporalio::Error::RPCError::Code::NOT_FOUND,
          raw_grpc_status: nil
        )
      )

      result = described_class.workflow_status(project)

      expect(result[:running]).to be false
      expect(result[:status]).to eq(:not_found)
    end
  end

  describe ".signal_sync" do
    let(:workflow_handle) { double("workflow_handle") } # rubocop:disable RSpec/VerifiedDoubles

    it "signals the poll workflow with request_sync" do
      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:signal)

      described_class.signal_sync(project)

      expect(temporal_client).to have_received(:workflow_handle).with("github-poll-#{project.id}")
      expect(workflow_handle).to have_received(:signal).with("request_sync")
    end

    it "handles missing workflow gracefully" do
      allow(temporal_client).to receive(:workflow_handle).and_raise(
        Temporalio::Error::RPCError.new(
          "workflow not found",
          code: Temporalio::Error::RPCError::Code::NOT_FOUND,
          raw_grpc_status: nil
        )
      )

      expect { described_class.signal_sync(project) }.not_to raise_error
    end

    it "re-raises non-NOT_FOUND RPC errors" do
      allow(temporal_client).to receive(:workflow_handle).and_raise(
        Temporalio::Error::RPCError.new(
          "unavailable",
          code: Temporalio::Error::RPCError::Code::UNAVAILABLE,
          raw_grpc_status: nil
        )
      )

      expect { described_class.signal_sync(project) }.to raise_error(Temporalio::Error::RPCError)
    end
  end

  describe ".restart_polling" do
    let(:workflow_handle) { double("workflow_handle") } # rubocop:disable RSpec/VerifiedDoubles

    it "terminates the workflow and starts a new one" do
      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:terminate)

      result = described_class.restart_polling(project, reason: "test restart")

      expect(workflow_handle).to have_received(:terminate).with("test restart")
      expect(temporal_client).to have_received(:start_workflow).at_least(:once)
      expect(result).to be(true)
    end

    it "starts a new workflow even if terminate fails with not found" do
      allow(temporal_client).to receive(:workflow_handle).and_raise(
        Temporalio::Error::RPCError.new(
          "not found",
          code: Temporalio::Error::RPCError::Code::NOT_FOUND,
          raw_grpc_status: nil
        )
      )

      result = described_class.restart_polling(project)

      expect(temporal_client).to have_received(:start_workflow).at_least(:once)
      expect(result).to be(true)
    end

    it "re-raises workflow conflicts after terminate during restart" do
      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:terminate)
      allow(temporal_client).to receive(:start_workflow).and_raise(
        Temporalio::Error::WorkflowAlreadyStartedError.new(
          workflow_id: "github-poll-#{project.id}",
          workflow_type: "GitHubPollWorkflow",
          run_id: "test-run-id"
        )
      )

      expect { described_class.restart_polling(project) }
        .to raise_error(Temporalio::Error::WorkflowAlreadyStartedError)
    end

    it "re-raises non-NOT_FOUND RPC errors" do
      allow(temporal_client).to receive(:workflow_handle).and_raise(
        Temporalio::Error::RPCError.new(
          "unavailable",
          code: Temporalio::Error::RPCError::Code::UNAVAILABLE,
          raw_grpc_status: nil
        )
      )

      expect { described_class.restart_polling(project) }.to raise_error(Temporalio::Error::RPCError)
    end
  end

  describe ".restart_all_polling" do
    it "restarts workflows for all polling-enabled projects" do
      polling_project = create(:project)

      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:terminate)

      described_class.restart_all_polling(reason: "deploy")

      expect(temporal_client).to have_received(:workflow_handle)
        .with("github-poll-#{polling_project.id}").at_least(:once)
      expect(temporal_client).to have_received(:start_workflow).with(
        Workflows::GitHubPollWorkflow,
        { project_id: polling_project.id },
        id: "github-poll-#{polling_project.id}",
        task_queue: "paid-poll-tasks"
      ).at_least(:once)
    end

    it "skips inactive projects" do
      workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
      allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
      allow(workflow_handle).to receive(:terminate)
      inactive_project = create(:project, :inactive)

      described_class.restart_all_polling(reason: "deploy")

      expect(temporal_client).not_to have_received(:start_workflow).with(
        Workflows::GitHubPollWorkflow,
        { project_id: inactive_project.id },
        id: "github-poll-#{inactive_project.id}",
        task_queue: "paid-poll-tasks"
      )
    end

    it "continues processing other projects when one fails" do
      create(:project)
      create(:project)

      call_count = 0
      allow(temporal_client).to receive(:workflow_handle) do
        call_count += 1
        if call_count == 1
          raise Temporalio::Error::RPCError.new(
            "connection error",
            code: Temporalio::Error::RPCError::Code::UNAVAILABLE,
            raw_grpc_status: nil
          )
        end
        wh = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
        allow(wh).to receive(:terminate)
        wh
      end

      expect { described_class.restart_all_polling }.not_to raise_error
    end
  end
end
