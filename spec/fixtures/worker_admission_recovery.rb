# frozen_string_literal: true

require_relative "worker_admission_native"
require "fileutils"
require "open3"
require "rbconfig"
require "timeout"

module WorkerAdmissionRecovery
  class Hold < Temporalio::Activity::Definition
    def execute(kind, directory)
      File.write(File.join(directory, "started-#{kind}"), "started")
      context = Temporalio::Activity::Context.current
      until File.exist?(File.join(directory, "release-#{kind}"))
        context.cancellation.check!
        context.heartbeat(kind)
        sleep 0.025
      end
      kind
    end
  end

  class Remote < Temporalio::Workflow::Definition
    def execute(directory)
      Temporalio::Workflow.execute_activity(Hold, "remote", directory,
        start_to_close_timeout: 120, heartbeat_timeout: 5)
    end
  end

  class Local < Temporalio::Workflow::Definition
    def execute(directory)
      Temporalio::Workflow.execute_local_activity(Hold, "local", directory, start_to_close_timeout: 120)
    end
  end

  def self.child
    generation = ENV.fetch("GENERATION")
    directory = ENV.fetch("CONTROL_DIRECTORY")
    client = Temporalio::Client.connect(ENV.fetch("TEMPORAL_ADDRESS"), "default",
      data_converter: Paid::TemporalDataConverter.new)
    workers = %w[poll agent].map do |role|
      marker = File.join(Dir.pwd, "paid-worker-ready-temporal_worker-#{role}")
      slots = role == "poll" ? 2 : 4
      profile = { "workflow_slots" => 4, "activity_slots" => slots, "local_activity_slots" => slots,
        "workflow_task_polls" => 4, "activity_task_polls" => slots }
      pool_directory = File.join(directory, "pool")
      admission = Paid::WorkerAdmission.boot_identity(workspace: Dir.pwd, revision: "a" * 40,
        profiles: { role => profile }, slot_pool_directory: pool_directory, readiness_file: marker,
        slot_pool_identity: Paid::WorkerAdmission.slot_pool_identity(directory: pool_directory, profiles: { role => profile }),
        deployment_revision: "source", service_identity: "b" * 64)
      if generation == "new"
        File.write(Paid::WorkerAdmission.request_path(marker), JSON.generate(kind: "standby", boot_id: admission.fetch("boot_id")), perm: 0o600)
      end
      worker = Temporalio::Worker.new(client:, task_queue: "#{ENV.fetch('QUEUE_PREFIX')}-#{role}",
        activities: [ Hold, WorkerAdmissionNative::Collect ],
        workflows: [ Remote, Local, WorkerAdmissionNative::Lifecycle ],
        deployment_options: Temporalio::Worker::DeploymentOptions.new(
          version: Temporalio::WorkerDeploymentVersion.new(deployment_name: "", build_id: "#{generation}-#{role}")
        ),
        graceful_shutdown_period: 30,
        tuner: Paid::WorkerAdmission.tuner(workflow_slots: 4, activity_slots: slots,
          local_activity_slots: slots, workflow_task_polls: 4, activity_task_polls: slots,
          readiness_file: marker, pool_directory:, role:),
        **Paid::WorkerAdmission::WORKFLOW_POLLER_OPTIONS,
        **Paid::WorkerAdmission.poller_options(workflow_task_polls: 4, activity_task_polls: slots))
      File.write(marker, JSON.generate(pid: Process.pid, revision: "a" * 40, admission:), perm: 0o600)
      worker
    end
    Temporalio::Worker.run_all(*workers, shutdown_signals: [ "TERM" ])
  end

  # @spec TEMPORAL-ORCHESTRATION-028
  def self.run
    Dir.mktmpdir("paid-native-recovery") do |directory|
      children = []
      Temporalio::Testing::WorkflowEnvironment.start_local(
        data_converter: Paid::TemporalDataConverter.new,
        dev_server_existing_path: ENV["TEMPORAL_CLI_PATH"], dev_server_startup_timeout: 30
      ) do |environment|
        queue = "paid-recovery-#{SecureRandom.uuid}"
        children << start_child(directory, "old", queue, environment)
        wait_for { File.exist?(File.join(directory, "old/paid-worker-ready-temporal_worker-agent")) }
        handles = [ Remote, Local ].map do |workflow|
          environment.client.start_workflow(workflow, directory, id: SecureRandom.uuid,
            task_queue: "#{queue}-poll", execution_timeout: 170)
        end
        wait_for { %w[remote local].all? { |kind| File.exist?(File.join(directory, "started-#{kind}")) } }
        children << start_child(directory, "new", queue, environment)
        wait_for { File.exist?(File.join(directory, "new/paid-worker-ready-temporal_worker-agent")) }
        raise "initial drain did not preserve active owners" unless handoff(directory) == "draining"

        gate = File.join(directory, "old/paid-worker-ready-temporal_worker-poll.admission.lock")
        File.unlink(gate)
        File.write(gate, "", perm: 0o600)
        raise "deleted active gate was treated as quiescent" unless handoff(directory) == "draining"
        File.write(File.join(directory, "release-remote"), "release")
        handles.first.result
        wait_for do
          handles.last.fetch_history_events.count { |event| event.workflow_task_started_event_attributes } >= 2
        end
        wait_for do
          File.open(File.join(directory, "old/paid-worker-ready-temporal_worker-agent.admission.lock"), File::RDWR) do |lock|
            lock.flock(File::LOCK_EX | File::LOCK_NB)
          end
        end
        raise "active local work lost its gate during heartbeat" unless handoff(directory) == "draining"
        raise "old worker exited with local work active" unless Process.kill(0, children.first)

        replacement = environment.client.start_workflow(WorkerAdmissionNative::Lifecycle, 42,
          id: SecureRandom.uuid, task_queue: "#{queue}-agent", execution_timeout: 60)
        raise "replacement work failed" unless replacement.result == 42
        File.write(File.join(directory, "release-local"), "release")
        raise "original local work failed" unless handles.last.result == "local"
        wait_for { handoff(directory) == "complete" }
        _, status = Process.wait2(children.shift)
        raise "old worker did not shut down gracefully" unless status.success?

        puts JSON.generate(deleted_gate_recovered: true, remote_preserved: true, # rubocop:disable RSpec/Output -- Subprocess acceptance result.
          local_preserved_through_heartbeat: true, replacement_completed: true)
      end
    ensure
      children&.each { |pid| stop_child(pid) }
    end
  end

  def self.start_child(directory, generation, queue, environment)
    workspace = File.join(directory, generation)
    FileUtils.mkdir_p(File.join(workspace, "bin"))
    File.write(File.join(workspace, "bin/temporal_worker"), "load #{__FILE__.dump}\nWorkerAdmissionRecovery.child\n")
    env = { "CONTROL_DIRECTORY" => directory, "GENERATION" => generation, "QUEUE_PREFIX" => queue,
      "TEMPORAL_ADDRESS" => environment.client.connection.options.target_host, "TEMPORAL_WORKER_MODE" => "agent" }
    Process.spawn(env, RbConfig.ruby, "bin/temporal_worker", chdir: workspace,
      out: File.join(directory, "#{generation}.log"), err: [ :child, :out ])
  end

  def self.handoff(directory)
    root = File.expand_path("../..", __dir__)
    script = <<~PYTHON
      import sys
      from pathlib import Path
      from rolling_worker_handoff import Handoff
      root=Path(sys.argv[1])
      paths=lambda generation: {role:root/generation/('paid-worker-ready-temporal_worker-'+role) for role in ('poll','agent')}
      h=Handoff(root/'state',paths('old'),paths('new'),compatible_workflows=True,
                check_source=lambda *_args,**_options:None,check_services=lambda *_args:None)
      print(h.run(.2))
    PYTHON
    output, status = Open3.capture2e({ "PYTHONPATH" => File.join(root, "bin/lib"), "PYTHONDONTWRITEBYTECODE" => "1" },
      "python3", "-c", script, directory)
    raise "handoff failed: #{output}" unless status.success?

    output.strip
  end

  def self.wait_for
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 120
    until yield
      raise "native recovery condition timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep 0.05
    end
  end

  def self.stop_child(pid)
    Process.kill("TERM", pid)
    Timeout.timeout(10) { Process.wait(pid) }
  rescue Timeout::Error
    Process.kill("KILL", pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end
end

WorkerAdmissionRecovery.run if $PROGRAM_NAME == __FILE__
