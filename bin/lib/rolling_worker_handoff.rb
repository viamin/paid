# frozen_string_literal: true

require "fileutils"
require_relative "rolling_worker_identity"
require_relative "rolling_worker_locks"

module Paid
  module WorkerAdmission
    # @spec TEMPORAL-ORCHESTRATION-028
    class RollingWorkerHandoff
      include RollingWorkerIdentity

      TERMINAL = %w[complete rolled_back].freeze
      ROLLBACK = %w[rollback_draining rollback_retiring].freeze
      PHASES = (%w[draining retiring] + TERMINAL + ROLLBACK).freeze

      def self.readiness_paths(directory)
        %w[poll agent].to_h { |role| [ role, File.join(directory, "paid-worker-ready-temporal_worker-#{role}") ] }
      end

      def initialize(directory, old_paths, new_paths, compatible_workflows:)
        @directory = File.expand_path(directory)
        @journal = File.join(@directory, "handoff.json")
        @old_paths = old_paths.transform_values { |path| File.expand_path(path) }
        @new_paths = new_paths.transform_values { |path| File.expand_path(path) }
        @compatible_workflows = compatible_workflows
      end

      def run(timeout, rollback: false)
        raise AdmissionError, "operator confirmation of workflow compatibility is required" unless @compatible_workflows.equal?(true)
        unless timeout.is_a?(Numeric) && timeout.finite? && timeout.positive? && timeout <= 120
          raise AdmissionError, "handoff observation timeout must be within 0..120 seconds"
        end
        unless (@old_paths.values + @new_paths.values).uniq.size == 4
          raise AdmissionError, "generations need distinct readiness paths"
        end
        FileUtils.mkdir_p(@directory, mode: 0o700)
        info = File.lstat(@directory)
        unless info.directory? && info.uid == Process.uid && (info.mode & 0o077).zero?
          raise AdmissionError, "state directory must be private and owned by this user"
        end

        with_lock(File.join(@directory, "controller.lock")) do
          @deadline = monotonic + timeout
          @state = load_state(rollback)
          with_lock(File.join(pool, "rolling-controller.lock")) do
            return verify_completion(rollback) if TERMINAL.include?(phase)

            claim_pool
            result = transfer(rollback || ROLLBACK.include?(phase))
            release_pool if TERMINAL.include?(result)
            result
          end
        end
      end

      def verify_standby(workers)
        @new_paths.each do |role, path|
          value = metadata(WorkerAdmission.request_path(path))
          raise AdmissionError, "replacement must be booted in its own standby generation" unless standby?(role, value, workers)
        end
      end

      def release_standby(pool_directory, workers, owner)
        with_lock(File.join(pool_directory, "rolling-controller.lock")) do
          if present?(File.join(pool_directory, "rolling-handoff.json"))
            raise AdmissionError, "another handoff owns the shared pool"
          end
          new_requests(:release, workers, owner)
        end
      end

      private

      def with_lock(path)
        WorkerAdmission.with_controller_lock(path) { yield }
      end

      def phase = @state.fetch("phase")
      def generation = @state.fetch("generation")
      def old = @state.fetch("old")
      def replacement = @state.fetch("new")
      def workers = old.values + replacement.values
      def pool = old.fetch("agent").fetch("slot_pool").fetch("directory")
      def path_record = { "old" => @old_paths, "new" => @new_paths }
      def request = { "generation" => generation, "kind" => "rolling" }
      def present?(path) = File.exist?(path) || File.symlink?(path)

      def save(new_phase = phase)
        @state["phase"] = new_phase
        WorkerAdmission.write_json(@journal, @state)
        new_phase
      end

      def load_state(rollback)
        return start(rollback) unless present?(@journal)

        state = metadata(@journal)
        unless PHASES.include?(state["phase"]) && state["compatible_workflows"].equal?(true)
          raise AdmissionError, "handoff journal phase or compatibility decision is invalid"
        end
        raise AdmissionError, "journal belongs to another handoff" unless state.fetch("paths") == path_record

        state
      end

      def start(rollback)
        raise AdmissionError, "no handoff to roll back" if rollback

        original = snapshot(@old_paths)
        target = snapshot(@new_paths)
        if original.values.map { |worker| worker.fetch("workspace") }.intersect?(target.values.map { |worker| worker.fetch("workspace") })
          raise AdmissionError, "replacement must use a separate immutable checkout"
        end
        check_services(original, target)
        all = original.values + target.values
        check_cohort(all)
        original.each { |role, worker| check_budget(role, worker, target.fetch(role)) }
        unless all.map { |worker| worker.fetch("slot_pool").fetch("directory") }.uniq.one?
          raise AdmissionError, "both roles must use one shared pool directory"
        end
        all.each { |worker| check_source(worker, @deadline) }
        @state = { "generation" => SecureRandom.uuid, "paths" => path_record, "old" => original, "new" => target,
                   "compatible_workflows" => true }
        verify_requests(@old_paths)
        verify_standby(target)
        save("draining")
        @state
      end

      def check_budget(role, worker, target)
        unless worker.fetch("slot_pool") == target.fetch("slot_pool") &&
            worker.fetch("profiles").fetch(role) == target.fetch("profiles").fetch(role)
          raise AdmissionError, "generations must share identical slot budgets and pool identity"
        end
      end

      def verify_completion(rollback)
        if rollback && phase == "complete"
          raise AdmissionError, "retired workers require a new reverse rolling update"
        end
        victims = phase == "complete" ? old : replacement
        raise AdmissionError, "completed journal still has a live original process" if victims.values.any? { |worker| live?(worker) }

        verify_survivor(phase == "rolled_back")
        release_pool
        phase
      end

      def pool_owner
        path = File.join(pool, "rolling-handoff.json")
        owner = { "generation" => generation, "journal" => File.realpath(@journal) }
        if present?(path) && metadata(path) != owner
          raise AdmissionError, "another handoff is pending; finish its recorded journal before starting another"
        end
        [ path, owner ]
      end

      def claim_pool
        path, owner = pool_owner
        WorkerAdmission.write_json(path, owner) unless present?(path)
      end

      def release_pool
        path, = pool_owner
        File.unlink(path) if present?(path)
      end

      def verify_requests(paths)
        paths.each_value do |path|
          file = WorkerAdmission.request_path(path)
          if present?(file) && metadata(file)["generation"] != generation
            raise AdmissionError, "another controller owns an admission request"
          end
        end
      end

      def fence(paths)
        verify_requests(paths)
        paths.each_value do |path|
          file = WorkerAdmission.request_path(path)
          next if present?(file)

          File.open(file, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |stream|
            stream.write(JSON.generate(request))
            stream.flush
            stream.fsync
          end
        end
      end

      def standby?(role, value, workers)
        value["kind"] == "standby" && value["boot_id"] == workers.fetch(role).fetch("boot_id")
      end

      def new_requests(action, workers = replacement, owner = generation)
        @new_paths.each do |role, path|
          file = WorkerAdmission.request_path(path)
          if present?(file)
            value = metadata(file)
            unless standby?(role, value, workers) || value["generation"] == owner
              raise AdmissionError, "another controller owns replacement admission"
            end
          end
          case action
          when :release then File.unlink(file) if present?(file)
          when :fence then WorkerAdmission.write_json(file, request)
          end
        end
      end

      def verify_survivor(rollback)
        paths, survivor = rollback ? [ @old_paths, old ] : [ @new_paths, replacement ]
        raise AdmissionError, "surviving generation was replaced" unless snapshot(paths) == survivor

        survivor.each_value { |worker| check_source(worker, @deadline) }
      end

      def transfer(rollback)
        raise AdmissionError, "retirement began; finish it before a reverse rolling update" if rollback && phase == "retiring"

        verify_requests(@old_paths)
        new_requests(:verify)
        check_cohort(workers)
        verify_survivor(rollback)
        if rollback && !ROLLBACK.include?(phase)
          new_requests(:fence)
          save("rollback_draining")
        end
        fence(@old_paths)
        paths, victims = rollback ? [ @new_paths, replacement ] : [ @old_paths, old ]
        fence(paths) if rollback
        drain(paths, victims, rollback)
      rescue StandardError
        # A conflicting journal never gains authority over another replacement.
        if @old_paths.values.all? { |path| present?(WorkerAdmission.request_path(path)) && metadata(WorkerAdmission.request_path(path))["generation"] == generation }
          new_requests(:fence)
        end
        raise
      end

      def drain(paths, victims, rollback)
        locks = []
        gates = {}
        # Inspect every victim before waiting on a lock or reopening admission.
        paths.sort.each do |role, path|
          file = File.open(WorkerAdmission.lock_path(path), File::RDWR | File::NOFOLLOW | File::NONBLOCK)
          locks << file
          gates[role] = private_inode(file)
        end
        changed = gates.keys.select { |role| gates.fetch(role) != inode(victims.fetch(role).fetch("admission_gate")) }
        check_changed_gates(changed, gates, rollback)
        new_requests(:release) unless rollback
        return phase unless acquire_locks(locks)
        return phase if changed.any? && !recover_gates(changed, gates)

        @state.delete("retirement_blocker")
        check_cohort(workers)
        verify_survivor(rollback)
        paths.each { |role, path| file_identity(WorkerAdmission.lock_path(path), gates.fetch(role)) }
        victims.each_value { |worker| verify_process(worker) } unless %w[retiring rollback_retiring].include?(phase)
        save(rollback ? "rollback_retiring" : "retiring")
        retire(victims, rollback)
      ensure
        locks.each(&:close)
      end

      def acquire_locks(locks)
        locks.each do |file|
          until file.flock(File::LOCK_EX | File::LOCK_NB)
            return false if monotonic >= @deadline

            sleep 0.02
          end
        end
        monotonic < @deadline
      end

      def check_changed_gates(changed, gates, rollback)
        if changed.empty?
          save if @state.delete("retirement_blocker")
          return
        end
        raise AdmissionError, "worker admission lock was replaced" if rollback

        if phase == "draining"
          verify_blocked_generation
          @state["retirement_blocker"] = { "reason" => "admission_gate_changed", "roles" => changed }
          save
        elsif phase == "retiring" && @state.dig("gate_recovery", "method") == "linux_fdinfo_flocks"
          raise AdmissionError, "recovery gate changed during retirement" unless @state.dig("gate_recovery", "gates") == gates.slice(*changed)

          verify_blocked_generation
        else
          raise AdmissionError, "worker admission lock was replaced"
        end
      end

      def verify_blocked_generation
        # Serving requires an intact shared budget even when retirement is blocked.
        old.each do |role, worker|
          next if phase == "retiring" && !live?(worker)

          marker = metadata(@old_paths.fetch(role))
          unless marker["admission"] == worker && marker["pid"] == worker["pid"] && marker["revision"] == worker["revision"]
            raise AdmissionError, "original boot metadata changed"
          end
          verify_process(worker)
          check_source(worker, @deadline)
          check_budget(role, worker, replacement.fetch(role))
          pool_check(worker.fetch("slot_pool"), role, worker.fetch("profiles").fetch(role))
        end
        check_services(old, replacement)
        check_cohort(workers)
        verify_survivor(false)
        @old_paths.each_value do |path|
          raise AdmissionError, "serving recovery requires owned original fences" unless metadata(WorkerAdmission.request_path(path)) == request
        end
        raise AdmissionError, "serving recovery observation budget expired" if monotonic >= @deadline
      end

      def recover_gates(changed, gates)
        loop do
          begin
            break if changed.all? { |role| !live?(old.fetch(role)) || gate_quiescent?(old.fetch(role), @deadline) }
          rescue AdmissionError
            @state["retirement_blocker"] ||= {}
            @state["retirement_blocker"]["quiescence"] = "unavailable"
            save
            return false
          end
          return false if monotonic >= @deadline

          sleep 0.02
        end
        verify_blocked_generation
        @state["gate_recovery"] = { "method" => "linux_fdinfo_flocks", "gates" => gates.slice(*changed) }
        true
      end

      def gate_quiescent?(worker, deadline)
        RollingWorkerLocks.new.quiescent?(worker.fetch("pid"), deadline)
      end

      def retire(victims, rollback)
        requested = @state["stop_requested"] ||= []
        # Legacy journals stored roles in sorted order. Preserve that order
        # when resuming an interrupted retirement across controller versions.
        victims.sort.each do |_, worker|
          token = "#{worker.fetch("pid")}:#{worker.fetch("process_start_ticks")}"
          next unless live?(worker) && !requested.include?(token)

          # A second TERM can force exit. Persist intent before sending the first.
          requested << token
          save
          stop_process(worker)
        end
        while victims.values.any? { |worker| live?(worker) }
          return phase if monotonic >= @deadline

          sleep 0.02
        end
        check_cohort(workers)
        if rollback
          verify_requests(@old_paths)
          @old_paths.each_value do |path|
            file = WorkerAdmission.request_path(path)
            File.unlink(file) if present?(file)
          end
        end
        save(rollback ? "rolled_back" : "complete")
      end
    end
  end
end

# Metadata-only entry point for the Python generation and executor managers.
if $PROGRAM_NAME == __FILE__
  begin
    paths = JSON.parse($stdin.read)
    puts JSON.generate(Paid::WorkerAdmission::RollingWorkerIdentity.snapshot(paths))
  rescue StandardError => error
    warn(error.is_a?(Paid::WorkerAdmission::AdmissionError) ? error.message : error.class.name)
    exit 1
  end
end
