# frozen_string_literal: true

require "rails_helper"
require "temporalio/client"

# @spec TEMPORAL-ORCHESTRATION-037
RSpec.describe TemporalWorkers::ClassifyPollProgress do
  let(:temporal_client) { instance_double(Temporalio::Client) }
  let(:pending_activities) { [] }
  let(:raw_description) do
    Temporalio::Api::WorkflowService::V1::DescribeWorkflowExecutionResponse.new(pending_activities:)
  end
  let(:now) { Time.current }

  before do
    allow(Paid).to receive_messages(temporal_client: temporal_client, poll_task_queue: "paid-poll-tasks")
    allow(temporal_client).to receive(:start_workflow)
  end

  around do |example|
    active_project_ids = Project.active.pluck(:id)
    Project.update_all(active: false)

    example.run
  ensure
    Project.where(id: active_project_ids).update_all(active: true)
  end

  describe "progressing poll role" do
    it "classifies fresh poll progress without consulting the server" do
      create(:project, poll_interval_seconds: 60, last_polled_at: 1.minute.ago)
      allow(temporal_client).to receive(:workflow_handle)

      result = classify

      expect(result).to have_attributes(state: :progressing, recovery: nil)
      expect(temporal_client).not_to have_received(:workflow_handle)
    end
  end

  describe "legitimate long activity" do
    it "does not classify a fresh server-observed activity heartbeat as stalled" do
      create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
      stub_running_workflow(heartbeat_at: 30.seconds.ago)

      result = classify

      expect(result).to have_attributes(state: :long_task, recovery: nil)
    end
  end

  describe "stalled poll worker" do
    it "bounds recovery to one admission-aware restart of the poll role only" do
      create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
      stub_running_workflow(heartbeat_at: nil)
      record_role(pid: 4242, ready_at: now - 1.hour, heartbeat_at: now - 30.seconds)

      result = classify

      expect(result).to be_stalled
      expect(result.recovery).to have_attributes(role: "poll", target_pids: [ 4242 ])
      expect(result.recovery.action).to eq(:admission_aware_restart)
      expect(result.recovery.attempt_limit).to eq(1)
      expect(result.recovery).to be_poll_role_only
      expect(result.evidence).to include(running_workflows: 1)
    end

    it "verifies a locally readable worker that stopped beating is still live" do
      Dir.mktmpdir("poll-progress-marker") do |directory|
        child = spawn_live_process
        write_role_marker(directory, pid: child, start_ticks: process_start_ticks(child))
        create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
        stub_running_workflow(heartbeat_at: nil)
        record_role(pid: child, ready_at: now - 1.hour, heartbeat_at: now - 1.hour)

        result = classify(env: { "WORKER_READINESS_FILE" => File.join(directory, "paid-worker-ready-jobs") })

        expect(result).to be_stalled
        expect(result.recovery.target_pids).to eq([ child ])
      ensure
        reap(child)
      end
    end

    it "requires the marker process identity to match, not merely the pid" do
      Dir.mktmpdir("poll-progress-marker") do |directory|
        child = spawn_live_process
        write_role_marker(directory, pid: child, start_ticks: process_start_ticks(child) + 1)
        create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
        stub_running_workflow(heartbeat_at: nil)
        record_role(pid: child, ready_at: now - 1.hour, heartbeat_at: now - 1.hour)

        result = classify(env: { "WORKER_READINESS_FILE" => File.join(directory, "paid-worker-ready-jobs") })

        expect(result.state).to eq(:process_down)
        expect(result.recovery).to be_nil
      ensure
        reap(child)
      end
    end

    it "classifies a live worker without server-owned poll work as idle, not stalled" do
      create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
      stub_workflow(status: Temporalio::Client::WorkflowExecutionStatus::TERMINATED)
      record_role(pid: 4242, ready_at: now - 1.hour, heartbeat_at: now - 30.seconds)

      result = classify

      expect(result).to have_attributes(state: :no_server_work, recovery: nil)
    end
  end

  describe "unknown ownership never authorizes a stop" do
    it "classifies a stale, locally unverifiable worker as unknown" do
      create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
      stub_running_workflow(heartbeat_at: nil)
      record_role(pid: 4242, ready_at: now - 1.hour, heartbeat_at: now - 1.hour)

      result = classify

      expect(result).to have_attributes(state: :unknown, recovery: nil)
    end

    it "ignores a marker that no observed readiness row claims" do
      Dir.mktmpdir("poll-progress-marker") do |directory|
        child = spawn_live_process
        write_role_marker(directory, pid: child, start_ticks: process_start_ticks(child))
        create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
        stub_running_workflow(heartbeat_at: nil)
        record_role(pid: 1_000, ready_at: now - 1.hour, heartbeat_at: now - 1.hour)

        result = classify(env: { "WORKER_READINESS_FILE" => File.join(directory, "paid-worker-ready-jobs") })

        expect(result).to have_attributes(state: :unknown, recovery: nil)
      ensure
        reap(child)
      end
    end
  end

  describe "visibility failure" do
    it "classifies a server visibility failure as unknown without recovery" do
      create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
      allow(temporal_client).to receive(:workflow_handle).and_raise(
        Temporalio::Error::RPCError.new("temporal unavailable",
          code: Temporalio::Error::RPCError::Code::UNAVAILABLE, raw_grpc_status: nil)
      )
      record_role(pid: 4242, ready_at: now - 1.hour, heartbeat_at: now - 30.seconds)

      result = classify

      expect(result).to have_attributes(state: :unknown, recovery: nil)
    end
  end

  describe "absent worker" do
    it "classifies a locally proved dead worker as process_down" do
      Dir.mktmpdir("poll-progress-marker") do |directory|
        dead = spawn_live_process(lifetime: 0.1)
        Process.wait(dead)
        write_role_marker(directory, pid: dead, start_ticks: 1)
        create(:project, poll_interval_seconds: 60, last_polled_at: 10.minutes.ago)
        stub_running_workflow(heartbeat_at: nil)
        record_role(pid: dead, ready_at: now - 1.hour, heartbeat_at: now - 1.hour)

        result = classify(env: { "WORKER_READINESS_FILE" => File.join(directory, "paid-worker-ready-jobs") })

        expect(result).to have_attributes(state: :process_down, recovery: nil)
      end
    end
  end

  describe "no observable workload" do
    it "classifies an environment without actively polling projects as unknown" do
      result = classify(projects: Project.active.where("poll_interval_seconds > 0"))

      expect(result).to have_attributes(state: :unknown, recovery: nil)
    end
  end

  def classify(projects: Project.active.where("poll_interval_seconds > 0"), env: ENV)
    described_class.call(projects:, env:, environment: Rails.env, clock: -> { now })
  end

  def stub_running_workflow(heartbeat_at:)
    if heartbeat_at
      pending_activities << Temporalio::Api::Workflow::V1::PendingActivityInfo.new(
        last_heartbeat_time: Google::Protobuf::Timestamp.from_time(heartbeat_at)
      )
    end
    stub_workflow(status: Temporalio::Client::WorkflowExecutionStatus::RUNNING)
  end

  def stub_workflow(status:)
    workflow_handle = double("workflow_handle") # rubocop:disable RSpec/VerifiedDoubles
    allow(temporal_client).to receive(:workflow_handle).and_return(workflow_handle)
    allow(workflow_handle).to receive(:describe).and_return(
      double("description", status: status, raw_description:) # rubocop:disable RSpec/VerifiedDoubles
    )
  end

  def record_role(pid:, ready_at:, heartbeat_at:, environment: Rails.env)
    WorkerReadinessObservation.record!(role: "poll", pid:, ready_at:, heartbeat_at:,
      revision: "0" * 40, deployment_revision: "0" * 40, environment:)
  end

  def write_role_marker(directory, pid:, start_ticks:)
    File.write(File.join(directory, "paid-worker-ready-temporal_worker-poll"),
      JSON.generate(pid:, ready_at: (now - 1.hour).utc.iso8601, revision: "0" * 40,
        admission: { "pid" => pid, "process_start_ticks" => start_ticks }))
  end

  def spawn_live_process(lifetime: 30)
    pid = Process.spawn(RbConfig.ruby, "-e", "sleep(#{lifetime})")
    wait_for_process(pid)
    pid
  end

  def wait_for_process(pid)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    until File.exist?("/proc/#{pid}/stat")
      raise "test process did not start" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep 0.01
    end
  end

  def process_start_ticks(pid)
    Paid::WorkerAdmission.proc_stat_field(File.read("/proc/#{pid}/stat"), 19).to_i
  end

  def reap(pid)
    Process.kill("TERM", pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end
end
