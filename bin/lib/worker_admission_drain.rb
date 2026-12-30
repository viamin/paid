# frozen_string_literal: true

require "json"
require "set"
require_relative "../../lib/paid/worker_admission"

module Paid
  module WorkerAdmission
    class AdmissionError < StandardError; end

    module_function

    def with_controller_lock(path)
      File.open(path, File::RDWR | File::CREAT | File::NOFOLLOW | File::NONBLOCK, 0o600) do |file|
        info = file.stat
        unless info.file? && info.uid == Process.uid && (info.mode & 0o077).zero?
          raise AdmissionError, "unsafe controller lock"
        end
        raise AdmissionError, "another controller owns the lock" unless file.flock(File::LOCK_EX | File::LOCK_NB)

        yield
      end
    end

    def read_json(path, private_file: false, limit: 65_536, expected_inode: nil)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        info = file.stat
        raise AdmissionError, "invalid admission metadata file" unless info.file? && info.size <= limit
        if expected_inode && [ info.dev, info.ino ] != expected_inode
          raise AdmissionError, "admission or pool file identity changed"
        end
        if private_file && (info.uid != Process.uid || (info.mode & 0o077).positive?)
          raise AdmissionError, "metadata must be a private regular file owned by this user"
        end

        bytes = file.read(limit + 1)
        raise AdmissionError, "invalid admission metadata file" if bytes.bytesize > limit

        value = JSON.parse(bytes)
        raise AdmissionError, "invalid admission metadata object" unless value.is_a?(Hash)

        value
      end
    end

    def write_json(path, value)
      temporary = "#{path}.#{SecureRandom.hex(16)}"
      File.open(temporary, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |file|
        file.write(JSON.generate(value))
        file.flush
        file.fsync
      end
      File.rename(temporary, path)
    ensure
      File.unlink(temporary) if temporary && File.exist?(temporary)
    end

    def start_ticks(pid, proc_root = "/proc")
      ticks = proc_stat_field(File.read(File.join(proc_root, pid.to_s, "stat")), 19)
      raise ArgumentError, "unknown process start identity" unless ticks&.match?(/\A\d+\z/)

      Integer(ticks, 10)
    end

    def process_identity(pid)
      ticks = start_ticks(pid)
      arguments = File.binread("/proc/#{pid}/cmdline").split("\0")
      workspace = File.realpath("/proc/#{pid}/cwd")
      scripts = [ "bin/temporal_worker", "./bin/temporal_worker", File.join(workspace, "bin/temporal_worker") ]
      raise AdmissionError, "process is not the expected Temporal worker" if (arguments & scripts).empty?
      raise AdmissionError, "worker process changed during observation" unless start_ticks(pid) == ticks

      { "start_ticks" => ticks, "workspace" => workspace }
    end

    def descends_from?(pid, ancestor, processes)
      visited = Set.new
      while processes.key?(pid) && visited.add?(pid)
        return true if pid == ancestor

        pid = processes.fetch(pid).fetch("parent")
      end
      false
    end

    def supervisor_cohort(workspace, supervisors, processes)
      raise AdmissionError, "both supervisor roles are required" unless supervisors.keys.sort == %w[agent poll]

      workers = processes.select { |_, process| !process["worker_roles"].to_a.empty? }
      result = supervisors.to_h do |role, identity|
        parent = identity.fetch("pid")
        unless processes.dig(parent, "start_ticks") == identity.fetch("start_ticks")
          raise AdmissionError, "supervisor process changed"
        end
        descendants = workers.select { |pid, _| descends_from?(pid, parent, processes) }
        unless descendants.values.all? { |worker| worker["workspace"] == workspace }
          raise AdmissionError, "supervisor worker workspace is unknown"
        end
        candidates = descendants.select { |_, worker| worker.fetch("worker_roles").include?(role) }
        raise AdmissionError, "supervisor role does not resolve to exactly one worker" unless candidates.size == 1

        pid, worker = candidates.first
        [ role, { "pid" => pid, "start_ticks" => worker.fetch("start_ticks") } ]
      end
      covered = result.values.map { |identity| identity.fetch("pid") }
      if workers.any? { |pid, worker| worker["workspace"] == workspace && !covered.include?(pid) }
        raise AdmissionError, "workspace has an uncovered Temporal worker"
      end
      result
    end

    # @spec TEMPORAL-ORCHESTRATION-021
    class Drain
      ROLES = %w[agent poll].freeze
      CHECKPOINTS = %w[draining stopping stopped setup starting].freeze
      REVISION = /\A[0-9a-f]{40}\z/
      UUID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i
      LOCK_FLAGS = File::RDWR | File::CREAT | File::NOFOLLOW | File::NONBLOCK

      attr_reader :controller, :locks, :requests, :generation, :journal, :acknowledged, :preserve_requests,
        :parent_pid, :update_phase

      def initialize(workspace, roles, target_revision, expected_processes, stopped: false, gate_paths: nil,
        identity_reader: WorkerAdmission.method(:process_identity), original_process_reader: WorkerAdmission.method(:start_ticks))
        @workspace = File.realpath(workspace)
        @roles = self.class.normalize_roles(roles)
        @original_roles = @roles.dup
        @gates = (gate_paths || @roles.values).map { |path| self.class.normalize_path(path) }.uniq.sort
        unless @gates.size.between?(1, 4) && (@roles.values - @gates).empty?
          raise AdmissionError, "launch-path gate coverage is incomplete"
        end
        raise AdmissionError, "target revision is unknown" unless REVISION.match?(target_revision)
        raise AdmissionError, "stopped recovery requires an explicitly empty cohort" if stopped && expected_processes != {}

        @target_revision = target_revision
        @expected_processes = stopped ? {} : self.class.validate_processes(expected_processes)
        @stopped = stopped
        @identity_reader = identity_reader
        @original_process_reader = original_process_reader
        @directory = File.join(@workspace, "tmp")
        @journal = File.join(@directory, "worker-admission.json")
        @generation = SecureRandom.uuid
        @parent_pid = Process.ppid
        @update_phase = "draining"
        @locks = []
        @requests = []
        @snapshots = {}
        @target_snapshots = {}
        @target_paths = {}
        @acknowledged = @completed = @preserve_requests = false
      end

      def request_paths
        @gates.map { |path| WorkerAdmission.request_path(path) }
      end

      def snapshot(role, processes = @expected_processes, roles: @roles)
        marker = WorkerAdmission.read_json(roles.fetch(role))
        admission = marker["admission"]
        unless admission.is_a?(Hash) && admission["protocol"].eql?(PROTOCOL) && admission["scope"] == SCOPE
          raise AdmissionError, "worker lacks supported admission capability"
        end
        raise AdmissionError, "worker belongs to another workspace" unless admission["workspace"] == @workspace
        raise AdmissionError, "worker revision is unknown" unless REVISION.match?(admission["revision"].to_s)
        unless marker["revision"] == admission["revision"] && marker["pid"].eql?(admission["pid"])
          raise AdmissionError, "worker boot metadata disagrees"
        end
        pid = admission["pid"]
        unless positive_integer?(pid) && UUID.match?(admission["boot_id"].to_s)
          raise AdmissionError, "worker identity or role is unknown"
        end
        profile = admission.fetch("profiles").fetch(role)
        unless profile.is_a?(Hash) && profile.keys.sort == PROFILE_FIELDS && profile.values.all? { |value| positive_integer?(value) }
          raise AdmissionError, "worker profile is incomplete"
        end
        ticks = admission["process_start_ticks"]
        actual = @identity_reader.call(pid)
        unless actual.eql?({ "start_ticks" => ticks, "workspace" => @workspace })
          raise AdmissionError, "worker process was replaced"
        end
        unless processes.fetch(role).eql?({ "pid" => pid, "start_ticks" => ticks })
          raise AdmissionError, "readiness does not cover the supervisor-owned worker"
        end
        admission
      rescue KeyError, TypeError, ArgumentError, SystemCallError
        raise AdmissionError, "worker identity or role is unknown"
      end

      def serialize
        Dir.mkdir(@directory) unless File.directory?(@directory)
        lock = open_lock(File.join(@directory, "worker-admission.controller.lock"))
        unless lock.flock(File::LOCK_EX | File::LOCK_NB)
          lock.close
          raise Errno::EWOULDBLOCK
        end
        @controller = lock
      end

      def acquire(timeout)
        raise AdmissionError, "an empty cohort is only valid for explicit recovery" if @stopped

        deadline = deadline_for(timeout)
        serialize
        if File.exist?(journal) && !%w[aborted resumed retired].include?(WorkerAdmission.read_json(journal)["phase"])
          raise AdmissionError, "previous generation requires explicit recovery"
        end
        @snapshots = current_snapshots
        record("requested")
        acknowledge(deadline, @snapshots)
      rescue StandardError
        close
        raise
      end

      def checkpoint(phase)
        unless @acknowledged && @controller && CHECKPOINTS.include?(phase) && CHECKPOINTS.include?(@update_phase)
          raise AdmissionError, "invalid acknowledged update checkpoint"
        end
        raise AdmissionError, "update checkpoint cannot move backwards" if CHECKPOINTS.index(phase) < CHECKPOINTS.index(@update_phase)

        verify_originals_gone(ROLES) if %w[stopped setup starting].include?(phase)
        @update_phase = phase
        record("acknowledged")
      end

      def abort
        unless @acknowledged && @controller && @update_phase == "draining" && !@stopped
          raise AdmissionError, "only the serialized pre-stop owner can abort"
        end
        raise AdmissionError, "worker identity changed while draining" unless current_snapshots == @snapshots

        remove_requests
        record("aborted")
        @acknowledged = @preserve_requests = false
        close
      end

      def resume(revision, expected_processes, roles: nil)
        paths = roles ? self.class.normalize_roles(roles) : @roles
        raise AdmissionError, "target launch paths were not fenced" unless (paths.values - @gates).empty?

        processes = self.class.validate_processes(expected_processes)
        return verify_finished_resume(revision, processes, paths) if @completed
        raise AdmissionError, "no complete acknowledgement" unless @controller && @acknowledged && revision == @target_revision

        target = ROLES.to_h { |role| [ role, snapshot(role, processes, roles: paths) ] }
        raise AdmissionError, "target worker boot is not verified" unless target_roles(target).size == ROLES.size

        verify_originals_gone(ROLES)
        @expected_processes = processes
        @roles = @target_paths = paths
        @target_snapshots = target
        @update_phase = "resuming"
        record("resuming")
        remove_requests
        @update_phase = "complete"
        record("resumed")
        @completed = true
        @stopped = @acknowledged = @preserve_requests = false
        close
      end

      def close
        return unless @controller

        begin
          rollback_unacknowledged unless @acknowledged || @preserve_requests || @completed
        rescue StandardError
          @preserve_requests = true
          raise
        ensure
          @locks.each(&:close)
          @locks.clear
          @controller.close
          @controller = nil
        end
      end

      def recover(timeout)
        deadline = deadline_for(timeout)
        previous = previous_generation
        @generation = previous.fetch("generation")
        @update_phase = previous.fetch("update_phase", "draining")
        @target_snapshots = previous.fetch("target_snapshots", {})
        unless (CHECKPOINTS + %w[resuming complete]).include?(@update_phase)
          raise AdmissionError, "recorded update phase is unknown"
        end
        phase = previous["phase"]
        return recover_completed(previous, deadline) if phase == "resumed"
        raise AdmissionError, "generation does not require recovery" unless %w[requested acknowledged resuming].include?(phase)

        opening = phase == "resuming" || @update_phase == "resuming"
        current = recovery_cohort(previous, opening)
        unchanged = current == @snapshots
        restore_requests(allow_missing: opening || (phase == "requested" && unchanged))
        acknowledgement = acknowledge(deadline, current)
        acknowledgement.merge(recovery_action(current))
      rescue StandardError
        close
        raise
      end

      # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
      def retire(timeout)
        raise AdmissionError, "retirement requires a current cohort" if @stopped

        deadline = deadline_for(timeout, 120)
        previous = previous_generation
        unless previous["phase"] == "acknowledged" && previous["update_phase"] == "stopped"
          raise AdmissionError, "only the recorded historical stopped generation may retire"
        end
        unless @original_roles == @roles && previous.fetch("target_snapshots", {}) == {} && previous.fetch("target_roles", {}) == {}
          raise AdmissionError, "retirement launch-path coverage or replacement disagrees"
        end
        originals = self.class.validate_processes(previous["expected_processes"])
        @snapshots.each do |role, value|
          unless originals.fetch(role) == { "pid" => value["pid"], "start_ticks" => value["process_start_ticks"] }
            raise AdmissionError, "recorded original identity disagrees"
          end
        end
        current = current_snapshots
        if ROLES.any? { |role| current[role]["boot_id"] == @snapshots[role]["boot_id"] }
          raise AdmissionError, "current cohort retains an original boot identity"
        end
        verify_retirement(previous, current, deadline)
        generation = previous.fetch("generation")
        archive = File.join(@directory, "worker-admission-retired-#{generation}.json")
        archive_record(archive, previous)
        verify_retirement(previous, current, deadline)
        retirement = { archive: archive, current_snapshots: current, current_quiescence_acknowledged: false }
        WorkerAdmission.write_json(journal, previous.merge("phase" => "retired", "retirement" => retirement))
        { status: "retired", generation: generation, archive: archive, current_quiescence_acknowledged: false }
      ensure
        close
      end

      private

      def previous_generation
        serialize
        # Unknown or malformed recovery metadata must never reopen admission.
        @preserve_requests = true
        previous = WorkerAdmission.read_json(journal)
        unless previous["protocol"].eql?(PROTOCOL) && previous["workspace"] == @workspace && previous["target_revision"] == @target_revision
          raise AdmissionError, "recovery protocol, workspace or target disagrees"
        end
        unless UUID.match?(previous["generation"].to_s) && previous["generation"] == previous["generation"].downcase
          raise AdmissionError, "recorded generation is invalid"
        end
        @original_roles = self.class.normalize_roles(previous["roles"])
        gates = previous.fetch("gates", @original_roles.values)
        unless gates.is_a?(Array) && gates.map { |path| self.class.normalize_path(path) }.uniq.sort == @gates && (@original_roles.values - @gates).empty?
          raise AdmissionError, "recorded launch-path gate coverage disagrees"
        end
        @snapshots = previous["snapshots"]
        unless @snapshots.is_a?(Hash) && @snapshots.keys.sort == ROLES && @snapshots.values.all? { |value| valid_original?(value) }
          raise AdmissionError, "recovery snapshots are incomplete"
        end
        previous
      end

      def valid_original?(value)
        value.is_a?(Hash) && value["workspace"] == @workspace && REVISION.match?(value["revision"].to_s) &&
          UUID.match?(value["boot_id"].to_s) && positive_integer?(value["pid"]) && positive_integer?(value["process_start_ticks"])
      end

      def recovery_cohort(previous, opening)
        if opening
          @target_paths = self.class.normalize_roles(previous["target_roles"])
          raise AdmissionError, "pending resume requires the recorded target cohort" if @stopped || @roles != @target_paths
        end
        if @stopped && previous["phase"] != "acknowledged"
          raise AdmissionError, "stopped recovery requires a previously complete acknowledgement"
        end
        current = @stopped ? {} : current_snapshots
        targets = target_roles(current)
        unless @stopped || current == @snapshots
          known = current.all? { |role, value| value == @snapshots[role] || targets.include?(role) }
          unless known && %w[acknowledged resuming].include?(previous["phase"])
            raise AdmissionError, "mixed or unknown worker boots require investigation before stop"
          end
        end
        if opening && (current != @target_snapshots || targets.size != ROLES.size)
          raise AdmissionError, "pending resume target boots changed"
        end
        raise AdmissionError, "active generation cannot claim completed phase" if @update_phase == "complete"

        verify_originals_gone(@stopped || %w[stopped setup starting].include?(@update_phase) ? ROLES : targets)
        current
      end

      def restore_requests(allow_missing:)
        request_paths.each do |path|
          raise AdmissionError, "recovery request ownership disagrees" unless owns_request?(WorkerAdmission.read_json(path))

          @requests << path
        rescue Errno::ENOENT
          raise AdmissionError, "acknowledged request is missing; investigate before stop" unless allow_missing
        end
      end

      def recovery_action(current)
        cohort, action = if @stopped
          [ "stopped", @update_phase == "starting" ? "start-target" : "setup-and-start-target" ]
        elsif current == @snapshots
          [ "unchanged", "stop-original-cohort" ]
        elsif target_roles(current).size == ROLES.size
          [ "target", "verify-and-resume-target" ]
        else
          [ "mixed", "finish-target-replacement" ]
        end
        { cohort: cohort, next_action: action, update_phase: @update_phase }
      end

      def recover_completed(previous, deadline)
        @completed = true
        paths = previous["target_roles"]
        @target_paths = self.class.normalize_roles(paths == {} || paths.nil? ? previous["roles"] : paths)
        raise AdmissionError, "completed target launch paths disagree" unless @roles == @target_paths

        verify_completed
        check_deadline(deadline)
        { generation: generation, roles: ROLES, completed: true, cohort: "target",
          next_action: "already-complete", update_phase: "complete" }
      end

      def verify_finished_resume(revision, processes, paths)
        unless revision == @target_revision && processes == @expected_processes && paths == @target_paths
          raise AdmissionError, "completed target cohort disagrees"
        end
        serialize unless @controller
        previous = WorkerAdmission.read_json(journal)
        unless previous["generation"] == generation && previous["phase"] == "resumed"
          raise AdmissionError, "completed generation changed"
        end
        verify_completed
      ensure
        close
      end

      def verify_completed
        raise AdmissionError, "completed target cohort is unknown" if @stopped

        current = current_snapshots
        unless current == @target_snapshots && current.values.all? { |value| value["revision"] == @target_revision }
          raise AdmissionError, "completed target boot changed"
        end
        verify_originals_gone(ROLES)
        verify_no_requests
      end

      def verify_no_requests
        if request_paths.any? { |path| File.exist?(path) || File.symlink?(path) }
          raise AdmissionError, "another admission request requires investigation"
        end
      end

      def verify_retirement(previous, current, deadline)
        verify_originals_gone(ROLES)
        raise AdmissionError, "current worker changed during retirement" unless current_snapshots == current

        verify_no_requests
        raise AdmissionError, "recorded generation changed during retirement" unless WorkerAdmission.read_json(journal) == previous

        check_deadline(deadline)
      end

      def archive_record(archive, previous)
        File.link(journal, archive)
      rescue Errno::EEXIST
        if File.symlink?(archive) || WorkerAdmission.read_json(archive) != previous
          raise AdmissionError, "retirement archive belongs to another record"
        end
      end

      def positive_integer?(value) = value.is_a?(Integer) && value.positive?
      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      def original_ticks(pid) = @original_process_reader.call(pid)
      def current_snapshots = ROLES.to_h { |role| [ role, snapshot(role) ] }

      def self.normalize_path(path)
        absolute = File.expand_path(path)
        File.join(File.realpath(File.dirname(absolute)), File.basename(absolute))
      end

      def self.normalize_roles(roles)
        raise AdmissionError, "both worker roles are required" unless roles.is_a?(Hash) && roles.keys.sort == ROLES

        roles.transform_values { |path| normalize_path(path) }
      end

      def self.validate_processes(processes)
        unless processes.is_a?(Hash) && processes.keys.sort == ROLES
          raise AdmissionError, "complete supervisor-owned process cohort is required"
        end
        processes.transform_values do |identity|
          unless identity.is_a?(Hash) && identity.keys.sort == %w[pid start_ticks] && identity.values.all? { |value| value.is_a?(Integer) && value.positive? }
            raise AdmissionError, "invalid supervisor-owned process identity"
          end
          identity.dup
        end
      end

      def deadline_for(timeout, maximum = 3600)
        unless timeout.is_a?(Numeric) && timeout.positive? && timeout <= maximum
          raise AdmissionError, "drain budget must be positive and at most #{maximum} seconds"
        end
        monotonic + timeout
      end

      def check_deadline(deadline)
        raise AdmissionError, "controller caller exited before complete acknowledgement" unless Process.ppid == parent_pid
        raise AdmissionError, "complete acknowledgement exceeded the existing drain budget" if monotonic >= deadline
      end

      def open_lock(path)
        file = File.open(path, LOCK_FLAGS, 0o600)
        file.close_on_exec = true
        return file if file.stat.file?

        file.close
        raise AdmissionError, "invalid admission lock inode"
      end

      def record(phase)
        WorkerAdmission.write_json(journal, {
          protocol: PROTOCOL, generation: generation, phase: phase, workspace: @workspace,
          roles: @original_roles, gates: @gates, target_roles: @target_paths, snapshots: @snapshots,
          target_revision: @target_revision, expected_processes: @expected_processes,
          update_phase: @update_phase, target_snapshots: @target_snapshots
        })
      end

      def publish_requests
        (request_paths - @requests).each do |path|
          temporary = "#{path}.#{SecureRandom.hex(16)}"
          WorkerAdmission.write_json(temporary, { protocol: PROTOCOL, generation: generation, workspace: @workspace })
          File.link(temporary, path)
          @requests << path
        ensure
          File.unlink(temporary) if temporary && File.exist?(temporary)
        end
      end

      def acquire_locks(deadline)
        inodes = Set.new
        @gates.each do |path|
          file = open_lock(WorkerAdmission.lock_path(path))
          @locks << file
          info = file.stat
          unless inodes.add?([ info.dev, info.ino ])
            @locks.pop.close
            next
          end
          loop do
            check_deadline(deadline)
            break if file.flock(File::LOCK_EX | File::LOCK_NB)

            sleep [ 0.05, [ 0, deadline - monotonic ].max ].min
          end
        end
      end

      def acknowledge(deadline, current)
        publish_requests
        acquire_locks(deadline)
        if @stopped
          verify_originals_gone(ROLES)
        elsif current_snapshots != current
          raise AdmissionError, "worker identity changed while draining"
        end
        check_deadline(deadline)
        record("acknowledged")
        check_deadline(deadline)
        @acknowledged = true
        { generation: generation, roles: ROLES, acknowledged: true }
      end

      def owns_request?(value)
        value["generation"] == generation && value["workspace"] == @workspace
      end

      def remove_requests
        @requests.each do |path|
          raise AdmissionError, "request generation ownership changed" unless owns_request?(WorkerAdmission.read_json(path))
        rescue Errno::ENOENT
          next
        end
        @requests.each do |path|
          File.unlink(path)
        rescue Errno::ENOENT
          next
        end
        @requests.clear
      end

      def rollback_unacknowledged
        # A link may have completed before the caller observed its outcome.
        (request_paths - @requests).each do |path|
          @requests << path if owns_request?(WorkerAdmission.read_json(path))
        rescue SystemCallError, JSON::ParserError
          next
        end
        return if @requests.empty?

        remove_requests
        record("aborted")
      end

      def verify_originals_gone(roles)
        identities = roles.map { |role| @snapshots.fetch(role).values_at("pid", "process_start_ticks") }
        identities.uniq.each do |pid, ticks|
          raise AdmissionError, "original worker process instance remains alive" if original_ticks(pid) == ticks
        rescue Errno::ENOENT, Errno::ESRCH
          next
        rescue SystemCallError, ArgumentError, IndexError
          raise AdmissionError, "original worker process visibility is unknown"
        end
      end

      def target_roles(current)
        current.filter_map do |role, value|
          original = @snapshots.fetch(role)
          next unless value["revision"] == @target_revision && value["boot_id"] != original["boot_id"]
          next if value.values_at("pid", "process_start_ticks") == original.values_at("pid", "process_start_ticks")

          role
        end
      end
    end
  end
end
