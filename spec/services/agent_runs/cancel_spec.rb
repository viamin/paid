# frozen_string_literal: true

require "rails_helper"

RSpec.describe AgentRuns::Cancel do
  describe ".call" do
    let(:project) { create(:project, :inactive) }
    let(:agent_run) { create(:agent_run, project: project, status: "running", started_at: 2.minutes.ago) }

    it "marks the run as cancelled" do
      described_class.call(agent_run: agent_run)

      expect(agent_run.reload.status).to eq("cancelled")
    end

    it "cancels the Temporal workflow when present" do
      handle = double(cancel: true)
      temporal_client = double(workflow_handle: handle)
      agent_run.update!(temporal_workflow_id: "workflow-123")

      allow(Paid).to receive(:temporal_client).and_return(temporal_client)

      described_class.call(agent_run: agent_run)

      expect(temporal_client).to have_received(:workflow_handle).with("workflow-123")
      expect(handle).to have_received(:cancel)
    end

    it "ignores not-found Temporal workflow errors" do
      error = Temporalio::Error::RPCError.allocate
      allow(error).to receive(:code).and_return(Temporalio::Error::RPCError::Code::NOT_FOUND)
      agent_run.update!(temporal_workflow_id: "workflow-123")

      handle = double
      allow(handle).to receive(:cancel).and_raise(error)
      temporal_client = double(workflow_handle: handle)
      allow(Paid).to receive(:temporal_client).and_return(temporal_client)

      expect { described_class.call(agent_run: agent_run) }.not_to raise_error
    end

    it "skips status update when skip_status_update is true" do
      agent_run.update!(status: "cancelled", completed_at: Time.current)

      expect {
        described_class.call(agent_run: agent_run, skip_status_update: true)
      }.not_to change { agent_run.reload.updated_at }
    end

    # @spec CONTAINER-RUNTIME-053
    it "completes cancellation after real cleanup clears execution references" do
      agent_run.update!(container_id: "container-123", container_host: "local")
      allow(Containers::PoolManager).to receive(:cleanup_claimed_container).and_return(true)

      expect(agent_run).to receive(:cancel!).once.and_call_original

      described_class.call(agent_run: agent_run)

      expect(agent_run.reload).to have_attributes(status: "cancelled", container_id: nil, container_host: nil)
    end

    # @spec CONTAINER-RUNTIME-053
    it "is idempotent for an already-clean cancelled run" do
      agent_run.cancel!

      expect { described_class.call(agent_run: agent_run) }
        .not_to change { agent_run.reload.attributes.slice("status", "completed_at", "error_message") }
    end

    # @spec CONTAINER-RUNTIME-053
    it "cleans up without changing status when skip_status_update is true" do
      agent_run.update!(container_id: "container-123", container_host: "local")
      allow(Containers::PoolManager).to receive(:cleanup_claimed_container).and_return(true)

      described_class.call(agent_run: agent_run, skip_status_update: true)

      expect(agent_run.reload).to have_attributes(status: "running", container_id: nil, container_host: nil)
    end

    it "cleans up the container when present" do
      agent_run.update!(container_id: "container-123")
      allow(agent_run).to receive(:cleanup_execution_environment)

      described_class.call(agent_run: agent_run)

      expect(agent_run).to have_received(:cleanup_execution_environment).with(force: true)
    end
  end
end
