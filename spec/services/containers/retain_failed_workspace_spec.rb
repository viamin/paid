# frozen_string_literal: true

require "rails_helper"

RSpec.describe Containers::RetainFailedWorkspace do # @spec CONTAINER-RUNTIME-092
  include_context "with stable project"

  let(:run) { create(:agent_run, :running, project:, goal: "create_pr", container_id: "owner", container_host: "remote") }

  before { allow(described_class).to receive(:disk_pressure?).and_return(false) }

  def reserve(container_id: "owner", reason: "timeout")
    described_class.call(agent_run: run, container_id:, reason:)
  end

  it "reserves an identified workspace without asserting recovered contents or success" do
    freeze_time do
      expect(reserve).to be(true)
      expect(run.reload.container_retained_until).to eq(4.hours.from_now)
      expect(run.external_metadata.fetch("failed_workspace_retention")).to include(
        "workspace_volume" => "paid-workspace-#{run.id}", "host" => "remote",
        "container_id" => "owner", "reason" => "timeout", "inspection_status" => "pending")
      expect(run.status).to eq("running")
      expect(run.result_commit_sha).to be_nil
    end
  end

  it "does not extend a reservation on repeated or expired delivery" do
    reserve
    expiry = run.reload.container_retained_until
    travel_to(expiry + 1.minute) do
      expect(reserve).to be(false)
      expect(run.reload.container_retained_until).to eq(expiry)
    end
  end

  it "does not reserve another container's workspace from a stale callback" do
    run.update!(container_id: "new-owner")
    expect(reserve).to be(false)
    expect(run.reload.container_retained_until).to be_nil
  end

  it "leaves unstarted, successful, cancelled and read-only runs alone" do
    run.update!(started_at: nil)
    expect(reserve).to be(false)
    run.update!(started_at: Time.current, status: "completed", completed_at: Time.current)
    expect(reserve).to be(false)
    run.update!(status: "cancelled")
    expect(reserve).to be(false)
    run.update!(status: "failed", goal: "review", source_pull_request_number: 42)
    expect(reserve).to be(false)
    expect(run.reload.container_retained_until).to be_nil
  end

  it "shortens the reservation under disk pressure" do
    allow(described_class).to receive(:disk_pressure?).and_return(true)
    freeze_time do
      reserve
      expect(run.reload.container_retained_until).to eq(1.hour.from_now)
    end
  end

  it "does not extend an existing shorter diagnostic deadline" do
    original = 20.minutes.from_now
    run.update!(container_retained_until: original)
    reserve
    expect(run.reload.container_retained_until).to be_within(1.second).of(original)
  end

  it "records the actual claimed pool workspace" do
    entry = create(:container_pool_entry, :claimed, project:, agent_run: run, container_id: "owner", container_host: "remote")
    reserve
    expect(run.reload.external_metadata.dig("failed_workspace_retention", "workspace_volume")).to eq(entry.workspace_volume)
  end

  it "blocks blind replacement only while the current execution's workspace is reserved" do
    reserve
    expect(run.reload.implementation_work_produced?).to be(true)
    travel_to(run.container_retained_until + 1.minute) do
      expect(run.implementation_work_produced?).to be(false)
    end
  end

  it "does not apply a previous execution's workspace-only disposition to a new execution" do
    reserve
    run.update!(started_at: run.started_at + 1.minute, container_id: "new-owner")
    expect(run.workspace_only_retention?).to be(false)
    expect(described_class.summary_for(run)["active"]).to be(false)
  end

  it "reserves fresh work for a new execution without reviving the previous execution" do
    reserve
    old_expiry = run.reload.container_retained_until
    travel_to(old_expiry + 1.minute) do
      run.update!(started_at: Time.current, container_id: "new-owner")
      expect(reserve(container_id: "owner")).to be(false)
      expect(reserve(container_id: "new-owner")).to be(true)
      expect(run.reload.container_retained_until).to be > old_expiry
    end
  end
end
