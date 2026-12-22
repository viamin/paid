# frozen_string_literal: true

require_relative "worker_admission_native"

module WorkerAdmissionServing
  class HeldActivity < Temporalio::Activity::Definition
    def initialize(started, release)
      super()
      @started = started
      @release = release
    end

    def execute
      @started << true
      @release.pop
      "preserved"
    end
  end

  class HeldWorkflow < Temporalio::Workflow::Definition
    def execute
      Temporalio::Workflow.execute_activity(HeldActivity, start_to_close_timeout: 90)
    end
  end

  # @spec TEMPORAL-ORCHESTRATION-028
  def self.run
    Dir.mktmpdir("paid-native-serving") do |directory|
      started = Queue.new
      release = Queue.new
      Temporalio::Testing::WorkflowEnvironment.start_local(
        data_converter: Paid::TemporalDataConverter.new,
        dev_server_existing_path: ENV["TEMPORAL_CLI_PATH"],
        dev_server_startup_timeout: 30
      ) do |environment|
        markers = %w[old new].to_h { |generation| [ generation, File.join(directory, generation) ] }
        queue = "paid-serving-#{SecureRandom.uuid}"
        File.write(Paid::WorkerAdmission.request_path(markers.fetch("new")), "standby")
        workers = markers.map do |generation, marker|
          Temporalio::Worker.new(
            client: environment.client, task_queue: queue,
            deployment_options: Temporalio::Worker::DeploymentOptions.new(
              version: Temporalio::WorkerDeploymentVersion.new(deployment_name: "", build_id: generation)
            ),
            activities: [ HeldActivity.new(started, release), WorkerAdmissionNative::Collect ],
            workflows: [ HeldWorkflow, WorkerAdmissionNative::Lifecycle ],
            tuner: Paid::WorkerAdmission.tuner(workflow_slots: 4, activity_slots: 4,
              local_activity_slots: 4, workflow_task_polls: 4, activity_task_polls: 4,
              readiness_file: marker, pool_directory: directory, role: "agent"),
            **Paid::WorkerAdmission::WORKFLOW_POLLER_OPTIONS,
            **Paid::WorkerAdmission.poller_options(workflow_task_polls: 4, activity_task_polls: 4)
          )
        end
        Temporalio::Worker.run_all(*workers) do
          held = environment.client.start_workflow(HeldWorkflow, id: SecureRandom.uuid,
            task_queue: queue, execution_timeout: 120)
          raise "old activity did not start" unless started.pop(timeout: 30)

          old_gate = Paid::WorkerAdmission.lock_path(markers.fetch("old"))
          File.rename(old_gate, "#{old_gate}.held")
          File.write(old_gate, "", mode: "w", perm: 0o600)
          File.write(Paid::WorkerAdmission.request_path(markers.fetch("old")), "draining")
          File.unlink(Paid::WorkerAdmission.request_path(markers.fetch("new")))
          handles = 8.times.map do |index|
            environment.client.start_workflow(WorkerAdmissionNative::Lifecycle, index,
              id: SecureRandom.uuid, task_queue: queue, execution_timeout: 120)
          end
          handles.each_with_index do |handle, index|
            raise "replacement result changed" unless handle.result == index
          end
          File.open("#{old_gate}.held", File::RDWR) do |gate|
            raise "old owner lost admission" if gate.flock(File::LOCK_EX | File::LOCK_NB)
          end
          raise "old owner lost its reservation" unless shared_activity_owners(directory).positive?

          release << true
          raise "old activity result changed" unless held.result == "preserved"
        ensure
          release << true if release.empty?
        end
      end
      puts JSON.generate(replacement_workflows_completed: 8, original_activity_preserved: true) # rubocop:disable RSpec/Output -- Subprocess acceptance result.
    end
  end

  def self.shared_activity_owners(directory)
    Dir[File.join(directory, "agent-activity-*.lock")].count do |path|
      File.open(path, File::RDWR) do |lease|
        !lease.flock(File::LOCK_EX | File::LOCK_NB)
      end
    end
  end
end

WorkerAdmissionServing.run if $PROGRAM_NAME == __FILE__
