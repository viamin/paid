# frozen_string_literal: true

require_relative "rolling_worker_handoff"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008 DEVELOPMENT-ENVIRONMENT-UPDATE-016
  class DevWorkerMaintenance
    include WorkerAdmission::RollingWorkerIdentity

    Error = WorkerAdmission::AdmissionError
    Handoff = WorkerAdmission::RollingWorkerHandoff
    Drain = WorkerAdmission::Drain

    def initialize(root, readiness, timeout:)
      @root = File.realpath(root)
      @readiness = readiness
      @directory = File.join(@root, "tmp/dev-worker-generations")
      @journal = File.join(@directory, "current.json")
      @timeout = timeout
    end

    def drain(state)
      if state["phase"] == "stopped"
        verify_stopped(state)
        return 4
      end
      unless %w[active maintenance].include?(state["phase"])
        raise Error, "finish or roll back the pending handoff before drained maintenance"
      end
      if state["phase"] == "maintenance" && state.fetch("stop_requested").any?
        return recover_stop(state)
      end

      paths = Handoff.readiness_paths(state.fetch("new_readiness"))
      workers = snapshot(paths)
      check_cohort(workers.values)
      if state["phase"] == "active"
        state.merge!("phase" => "maintenance", "maintenance_snapshots" => workers, "stop_requested" => [])
        WorkerAdmission.write_json(@journal, state)
      elsif workers != state.fetch("maintenance_snapshots")
        raise Error, "maintenance worker instances changed"
      end

      admission = Drain.new(workspace(workers), paths, state.fetch("target"), processes(workers))
      if File.exist?(admission.journal) && metadata(admission.journal)["phase"] == "acknowledged"
        admission.recover(@timeout)
      else
        admission.acquire(@timeout)
      end
      if block_given?
        begin
          yield
        rescue StandardError
          admission.abort
          raise
        end
      end
      admission.checkpoint("stopping")
      workers.each_value do |worker|
        next unless live?(worker)

        # Persist before TERM. An interrupted signal is never retried.
        state.fetch("stop_requested") << token(worker)
        WorkerAdmission.write_json(@journal, state)
        stop_process(worker)
      end
      deadline = monotonic + @timeout
      while workers.values.any? { |worker| original_present?(worker) }
        return 2 if monotonic >= deadline

        sleep 0.05
      end
      admission.checkpoint("stopped")
      record_stop(state)
    ensure
      admission&.close
    end

    def verify_stopped(state)
      unless state["phase"] == "stopped" && state["maintenance_snapshots"].is_a?(Hash)
        raise Error, "no verified managed maintenance stop"
      end
      verify_absence(state)
    end

    def finish_drained(state)
      raise Error, "no stopped maintenance generation" unless state["phase"] == "stopped"

      verify_receipt(state)
      current = snapshot(Handoff.readiness_paths(@readiness))
      revision = git(@root, monotonic + 5, "rev-parse", "HEAD")
      unless current.values.all? { |worker| worker.fetch("workspace") == @root && worker.fetch("revision") == revision }
        raise Error, "maintenance target primary cohort is not verified"
      end
      check_cohort(current.values)
      raise Error, "maintenance journal changed before archiving" unless metadata(@journal) == state

      archive = File.join(@directory, "maintenance-#{SecureRandom.hex(16)}.json")
      File.rename(@journal, archive)
      0
    end

    private

    def token(worker)
      "#{worker.fetch("pid")}:#{worker.fetch("process_start_ticks")}"
    end

    def processes(workers)
      workers.transform_values { |worker| { "pid" => worker.fetch("pid"), "start_ticks" => worker.fetch("process_start_ticks") } }
    end

    def workspace(workers)
      sources = workers.values.map { |worker| worker.fetch("workspace") }.uniq
      raise Error, "maintenance requires one worker source generation" unless sources.one?

      sources.first
    end

    def recover_stop(state)
      verify_receipt(state)
      workers = state.fetch("maintenance_snapshots")
      return 2 if workers.values.any? { |worker| original_present?(worker) }

      record_stop(state)
    end

    def record_stop(state)
      verify_absence(state)
      state["phase"] = "stopped"
      WorkerAdmission.write_json(@journal, state)
      4
    end

    def verify_absence(state)
      workers = state.fetch("maintenance_snapshots")
      check_cohort(workers.values)
      raise Error, "maintenance original remains alive" if workers.values.any? { |worker| original_present?(worker) }

      verify_receipt(state)
      WorkerAdmission::Cohort.new(@root).absent
    end

    def verify_receipt(state)
      workers = state.fetch("maintenance_snapshots")
      source = workspace(workers)
      paths = Handoff.readiness_paths(state.fetch("new_readiness"))
      record = metadata(File.join(source, "tmp/worker-admission.json"))
      unless workers.keys.sort == Drain::ROLES && record["protocol"].eql?(WorkerAdmission::PROTOCOL) &&
          record["phase"] == "acknowledged" && %w[stopping stopped].include?(record["update_phase"]) &&
          record["workspace"] == source && record["roles"] == paths && record["target_revision"] == state.fetch("target") &&
          record["snapshots"] == workers && record["expected_processes"] == processes(workers)
        raise Error, "maintenance acknowledgement does not match the recorded workers"
      end
      requested = state.fetch("stop_requested")
      unless requested.is_a?(Array) && requested.uniq == requested && (requested - workers.values.map { |worker| token(worker) }).empty?
        raise Error, "maintenance stop intent is invalid"
      end
    rescue Errno::ENOENT
      raise Error, "maintenance acknowledgement is missing"
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    $stdout.sync = true
    input = JSON.parse($stdin.readline)
    controller = Paid::DevWorkerMaintenance.new(input.fetch("root"), input.fetch("readiness"), timeout: input.fetch("timeout"))
    state = input.fetch("state")
    result = case input.fetch("operation")
    when "drain"
      controller.drain(state) do
        if input["revalidate"]
          puts JSON.generate("preflight" => nil)
          raise Paid::WorkerAdmission::AdmissionError, "executor revalidation rejected" unless $stdin.gets == "ready\n"
        end
      end
    else raise ArgumentError, "unknown maintenance operation"
    end
    puts JSON.generate("result" => { "status" => result, "state" => state })
  rescue Paid::WorkerAdmission::AdmissionError => error
    puts JSON.generate("admission_error" => error.message)
    exit 1
  rescue StandardError => error
    warn error.class.name
    exit 1
  end
end
