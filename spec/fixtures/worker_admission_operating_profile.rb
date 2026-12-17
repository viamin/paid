# frozen_string_literal: true

# Operating-profile interleaving acceptance for #5552: activity heartbeat
# recording and custom slot-used notifications must interleave without
# stalling task polling, at the configured poll-role profile (workflow slots
# 4, activity slots 2, pollers 4/2), through the real BaseActivity
# periodic-heartbeat helper and the real Paid payload converter, in a bounded
# subprocess. A deadlock is reported as a failure by the enclosing timeout.
# @spec TEMPORAL-ORCHESTRATION-036
require "bundler/setup"
require_relative "../../config/environment"
require "temporalio/testing"
require "temporalio/worker"
require_relative "../../bin/lib/worker_admission_slot_supplier"
require_relative "../../lib/paid/temporal_data_converter"

Rails.application.eager_load!
require_relative "../../app/temporal/activities/base_activity"

module WorkerAdmissionOperatingProfile
  # The observed stall shape: the activity thread records periodic
  # heartbeats (the exact `with_periodic_heartbeat` helper FetchIssues used)
  # while a worker thread executes the activity body, so Core's
  # slot-used notification for each newly polled task must interleave with a
  # heartbeat in flight.
  class PollActivity < Activities::BaseActivity
    def execute(value)
      with_periodic_heartbeat(value, interval: 0.05) do
        2.times { GC.start }
        sleep 0.1
        value
      end
    end
  end

  class PollCycle < Temporalio::Workflow::Definition
    def execute(value)
      Temporalio::Workflow.execute_activity(PollActivity, value,
        start_to_close_timeout: 30, heartbeat_timeout: 5)
    end
  end

  WORKFLOW_COUNT = 24
  OVERLAP_BATCH = 8

  def self.run
    result = { sdk: Temporalio::VERSION, role: "poll", workflow_slots: 4, activity_slots: 2,
      workflow_task_polls: 4, activity_task_polls: 2 }
    Dir.mktmpdir("paid-operating-profile") do |directory|
      readiness_file = File.join(directory, "ready")
      Temporalio::Testing::WorkflowEnvironment.start_local(
        data_converter: Paid::TemporalDataConverter.new,
        dev_server_existing_path: ENV["TEMPORAL_CLI_PATH"],
        dev_server_startup_timeout: 30
      ) do |environment|
        queue = "paid-operating-profile-#{SecureRandom.uuid}"
        worker = Temporalio::Worker.new(
          client: environment.client, task_queue: queue,
          activities: [ PollActivity ], workflows: [ PollCycle ],
          tuner: Paid::WorkerAdmission.tuner(workflow_slots: 4, activity_slots: 2,
            local_activity_slots: 2, workflow_task_polls: 4, activity_task_polls: 2,
            readiness_file:, pool_directory: directory, role: "poll"),
          **Paid::WorkerAdmission::WORKFLOW_POLLER_OPTIONS,
          **Paid::WorkerAdmission.poller_options(workflow_task_polls: 4, activity_task_polls: 2)
        )
        worker.run do
          handles = WORKFLOW_COUNT.times.map do |index|
            environment.client.start_workflow(PollCycle, index, id: "poll-cycle-#{index}",
              task_queue: queue, execution_timeout: 60)
          end
          handles.each_with_index do |handle, index|
            raise "interleaved activity result changed" unless handle.result == index
          end
          # New work must keep flowing after sustained heartbeat/notification
          # overlap: a stalled poller leaves these queued forever.
          overlap = OVERLAP_BATCH.times.map do |index|
            environment.client.start_workflow(PollCycle, WORKFLOW_COUNT + index,
              id: "post-overlap-#{index}", task_queue: queue, execution_timeout: 60)
          end
          overlap.each_with_index do |handle, index|
            raise "post-overlap result changed" unless handle.result == WORKFLOW_COUNT + index
          end
          result[:workflows_completed] = WORKFLOW_COUNT
          result[:post_overlap_completed] = OVERLAP_BATCH
        end
      end
      GC.start
      File.open(Paid::WorkerAdmission.lock_path(readiness_file), File::RDWR) do |lock|
        raise "admission lock leaked" unless lock.flock(File::LOCK_EX | File::LOCK_NB)
      end
      result[:admission_released] = true
      puts JSON.generate(result) # rubocop:disable RSpec/Output -- Subprocess acceptance result.
      true
    end
  end
end

exit(WorkerAdmissionOperatingProfile.run ? 0 : 1) if $PROGRAM_NAME == __FILE__
