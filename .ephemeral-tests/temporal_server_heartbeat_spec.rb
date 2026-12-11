# frozen_string_literal: true

require "rails_helper"
require "temporalio/testing/workflow_environment"
require "temporalio/worker"

module HeartbeatServerAcceptance
  class Activity < Temporalio::Activity::Definition
    def initialize(gate)
      @gate = gate
    end

    def execute
      Activities::RunAgentActivity.new.send(
        :with_periodic_heartbeat, "server_acceptance", interval: 0.1
      ) { @gate.pop }
    end
  end

  class Workflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.execute_activity(
        Activity,
        start_to_close_timeout: 30,
        heartbeat_timeout: 5,
        retry_policy: Temporalio::RetryPolicy.new(maximum_attempts: 1)
      )
    end
  end
end

RSpec.describe Activities::RunAgentActivity do
  let(:acknowledged_heartbeats) { Queue.new }

  def observe_real_heartbeat_calls(client)
    allow(client).to receive(:async_activity_handle).and_wrap_original do |original, token|
      handle = original.call(token)
      allow(handle).to receive(:heartbeat).and_wrap_original do |heartbeat, *details, **options|
        heartbeat.call(*details, **options).tap { acknowledged_heartbeats << details }
      end
      handle
    end
  end

  def with_server_worker(gate)
    Temporalio::Testing::WorkflowEnvironment.start_local do |server|
      allow(Paid).to receive(:temporal_worker_client).and_return(server.client)
      observe_real_heartbeat_calls(server.client)
      worker = Temporalio::Worker.new(
        client: server.client,
        task_queue: "paid-heartbeat-acceptance-#{SecureRandom.uuid}",
        workflows: [ HeartbeatServerAcceptance::Workflow ],
        activities: [ HeartbeatServerAcceptance::Activity.new(gate) ],
        tuner: Temporalio::Worker::Tuner.create_fixed(
          workflow_slots: 1, activity_slots: 1, local_activity_slots: 1
        )
      )
      worker.run { yield server, worker }
    end
  end

  def wait_for_server_heartbeat(handle)
    Timeout.timeout(10) do
      loop do
        info = handle.describe(
          rpc_options: Temporalio::Client::RPCOptions.new(timeout: 2)
        ).raw_description.pending_activities.first
        return info if info&.last_heartbeat_time&.seconds.to_i.positive?

        sleep 0.05
      end
    end
  end

  # @spec TEMPORAL-ORCHESTRATION-005
  it "publishes a server-observed heartbeat before blocked work finishes" do
    gate = Queue.new
    with_server_worker(gate) do |server, worker|
      handle = server.client.start_workflow(
        HeartbeatServerAcceptance::Workflow,
        id: "paid-heartbeat-acceptance-#{SecureRandom.uuid}",
        task_queue: worker.task_queue,
        execution_timeout: 30
      )
      begin
        info = wait_for_server_heartbeat(handle)
        details = server.client.data_converter.from_payloads(info.heartbeat_details)
        expect(details).to eq([ "server_acceptance" ])
        expect(Timeout.timeout(2) { acknowledged_heartbeats.pop }).to eq([ "server_acceptance" ])
        expect(gate).to be_empty
        File.write("tmp/test_prof/server-heartbeat-acceptance.json", JSON.pretty_generate(
          canonical: "946297e2634323da35605eceff0171cec7ca15e2",
          source_sha256: Digest::SHA256.file(Rails.root.join("app/temporal/activities/run_agent_activity.rb")).hexdigest,
          sdk_version: Temporalio::VERSION,
          isolated_test_server: true,
          operating_namespace_used: false,
          synchronous_heartbeat_rpc_acknowledged: true,
          server_heartbeat_seconds: info.last_heartbeat_time.seconds,
          server_heartbeat_nanos: info.last_heartbeat_time.nanos,
          server_heartbeat_details: details,
          provider_gate_still_blocked: gate.empty?
        ))
      ensure
        gate << "complete"
      end
      expect(handle.result(rpc_options: Temporalio::Client::RPCOptions.new(timeout: 10))).to eq("complete")
    end
  end
end
