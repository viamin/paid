# frozen_string_literal: true

require_relative "worker_admission_native"

module WorkerAdmissionIdle
  # @spec TEMPORAL-ORCHESTRATION-021
  def self.run
    result = { sdk: Temporalio::VERSION, idle_acknowledged: false, workers_stayed_live: false }
    Dir.mktmpdir("paid-native-idle") do |directory|
      markers = %w[poll agent].to_h { |role| [ role, File.join(directory, "ready-#{role}") ] }
      locks = {}
      Temporalio::Testing::WorkflowEnvironment.start_local(
        data_converter: Paid::TemporalDataConverter.new,
        dev_server_existing_path: ENV.fetch("TEMPORAL_CLI_PATH"),
        dev_server_startup_timeout: 30
      ) do |environment|
        workers = markers.map do |role, marker|
          slots = role == "poll" ? 2 : 4
          Temporalio::Worker.new(
            client: environment.client, task_queue: "paid-idle-#{role}-#{SecureRandom.uuid}",
            activities: [ WorkerAdmissionNative::Collect ], workflows: [ WorkerAdmissionNative::Lifecycle ],
            tuner: Paid::WorkerAdmission.tuner(workflow_slots: 4, activity_slots: slots,
              local_activity_slots: slots, workflow_task_polls: 4, activity_task_polls: slots,
              readiness_file: marker, pool_directory: directory, role: role),
            **Paid::WorkerAdmission::WORKFLOW_POLLER_OPTIONS,
            **Paid::WorkerAdmission.poller_options(workflow_task_polls: 4, activity_task_polls: slots)
          )
        end
        Temporalio::Worker.run_all(*workers) do
          markers.each do |role, marker|
            lock = File.open(Paid::WorkerAdmission.lock_path(marker), File::RDWR)
            locks[role] = lock
            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
            loop do
              break unless lock.flock(File::LOCK_EX | File::LOCK_NB)

              lock.flock(File::LOCK_UN)
              raise "SDK did not reserve #{role} slots" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

              sleep 0.05
            end
          end
          generation = SecureRandom.uuid
          markers.each_value do |marker|
            File.write(Paid::WorkerAdmission.request_path(marker), JSON.generate(generation: generation, workspace: directory))
          end
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          held = {}
          loop do
            locks.each { |role, lock| held[role] = true if !held[role] && lock.flock(File::LOCK_EX | File::LOCK_NB) }
            result[:idle_acknowledged] = held.length == markers.length
            break if result[:idle_acknowledged] || Process.clock_gettime(Process::CLOCK_MONOTONIC) - started >= 120

            sleep 0.05
          end
          result[:elapsed_seconds] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
          result[:acknowledged_roles] = held.keys
          result[:workers_stayed_live] = true
          locks.each_value { |lock| lock.flock(File::LOCK_UN) }
        end
      end
      result[:post_shutdown_released] = locks.values.all? { |lock| lock.flock(File::LOCK_EX | File::LOCK_NB) }
      locks.each_value(&:close)
    end
    puts JSON.generate(result) # rubocop:disable RSpec/Output -- Subprocess acceptance result.
    result[:idle_acknowledged] && result[:post_shutdown_released]
  end
end

exit(WorkerAdmissionIdle.run ? 0 : 1) if $PROGRAM_NAME == __FILE__
