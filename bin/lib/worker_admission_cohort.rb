# frozen_string_literal: true

require "optparse"
require_relative "worker_admission_drain"
require_relative "../../lib/paid/temporal_worker_config"

module Paid
  module WorkerAdmission
    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006 DEVELOPMENT-ENVIRONMENT-UPDATE-009
    class Cohort
      MARKER = "paid-worker-ready-temporal_worker"
      LIMIT = 65_536
      MODE_KEY = "TEMPORAL_WORKER_MODE"

      def initialize(workspace, proc_root: "/proc")
        @workspace = File.realpath(workspace)
        @proc_root = proc_root
      end

      def discover(status)
        rows = supervisor_rows(status)
        deadline = observation_deadline
        first = supervised_workers(rows, process_snapshot(deadline))
        unless supervised_workers(rows, process_snapshot(deadline)) == first
          raise AdmissionError, "supervisor cohort changed during observation"
        end
        first.last
      end

      def verify_coverage(snapshots)
        workspaces = snapshots.map { |snapshot| snapshot.fetch("workspace") }
        expected = snapshots.map { |snapshot| snapshot.fetch("pid") }
        process_snapshot(observation_deadline).each do |pid, record|
          if record["worker_roles"] && workspaces.include?(record["workspace"]) && !expected.include?(pid)
            raise AdmissionError, "source generation has an uncovered worker process"
          end
        end
      end

      def absent
        deadline = observation_deadline
        2.times do
          if process_snapshot(deadline).values.any? { |record| record["workspace"] == @workspace && record["worker_roles"] }
            raise AdmissionError, "workspace still has a Temporal worker"
          end
        end
        { absent: true }
      end

      def original_cohort_gone(cohort)
        Drain.validate_processes(cohort).values.uniq.each do |identity|
          if WorkerAdmission.start_ticks(identity.fetch("pid"), @proc_root) == identity.fetch("start_ticks")
            raise AdmissionError, "original worker process instance remains alive"
          end
        rescue Errno::ENOENT, Errno::ESRCH
          next
        end
        { gone: true }
      end

      def readiness_paths(cohort, directory)
        identities = Drain.validate_processes(cohort)
        directory = readiness_directory(directory)
        if identities["agent"] != identities["poll"]
          return identities.keys.to_h { |role| [ role, File.join(directory, "#{MARKER}-#{role}") ] }
        end
        canonical = File.join(directory, "#{MARKER}-both")
        if File.file?(File.join(directory, MARKER)) || !File.file?(canonical)
          raise AdmissionError, "both-mode worker readiness marker is legacy or unavailable"
        end
        identities.transform_values { canonical }
      end

      def verify_target(cohort, directory, revision)
        paths = readiness_paths(cohort, directory)
        reader = Drain.new(@workspace, paths, revision, cohort)
        unless paths.keys.all? { |role| reader.snapshot(role)["revision"] == revision }
          raise AdmissionError, "target boot revision is not verified"
        end
      end

      def journal_context
        value = WorkerAdmission.read_json(File.join(@workspace, "tmp/worker-admission.json"))
        unless value["protocol"].eql?(PROTOCOL) && value["workspace"] == @workspace
          raise AdmissionError, "recorded recovery context is unsupported"
        end
        target = value["target_revision"]
        raise AdmissionError, "recorded target revision is unknown" unless target.is_a?(String) && Drain::REVISION.match?(target)

        roles = Drain.normalize_roles(value["roles"])
        gates = value.fetch("gates", roles.values)
        raise AdmissionError, "recorded launch paths are invalid" unless gates.is_a?(Array)

        gates = gates.map { |path| Drain.normalize_path(path) }.uniq
        parents = gates.map { |path| File.dirname(path) }.uniq
        raise AdmissionError, "recorded readiness directory is ambiguous" unless parents.one?

        directory = readiness_directory(parents.first)
        expected = [ MARKER, "#{MARKER}-both", "#{MARKER}-poll", "#{MARKER}-agent" ].map { |name| File.join(directory, name) }
        unless gates.sort == expected.sort && (roles.values - gates).empty?
          raise AdmissionError, "recorded generation lacks complete launch-path coverage"
        end
        { target_revision: target, readiness_directory: directory, roles: roles }
      end

      def controller_identity(pid, parent)
        directory = File.join(@proc_root, pid.to_s)
        record = process_stat(directory)
        unless record["parent"] == parent && File.realpath(File.join(directory, "cwd")) == @workspace
          raise AdmissionError, "controller child identity disagrees"
        end
        record.merge("pid" => pid)
      end

      def reap_controller(identity)
        unless identity.is_a?(Hash) && identity.keys.sort == %w[parent pid start_ticks] &&
            identity.values.all? { |value| value.is_a?(Integer) && value.positive? }
          raise AdmissionError, "controller identity is invalid"
        end

        # Open the kernel handle first. A PID reused after verification cannot
        # redirect either signal to a different process.
        require_relative "worker_admission_pidfd"
        handle = Pidfd.open(identity.fetch("pid"))
        unless controller_matches?(identity)
          return { original_absent: true, wait_safe: false }
        end

        Pidfd.wait_for_exit(handle)
        { original_absent: true, wait_safe: true }
      rescue Errno::ESRCH, Errno::ENOENT
        { original_absent: true, wait_safe: true }
      ensure
        handle&.close
      end

      private

      def controller_matches?(identity)
        controller_identity(identity.fetch("pid"), identity.fetch("parent")) == identity
      rescue AdmissionError
        false
      end

      def readiness_directory(path)
        directory = File.realpath(path)
        raise AdmissionError, "readiness directory contains control characters" if directory.match?(/[\x00-\x1f]/)

        directory
      end

      def observation_deadline
        Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      end

      def bounded_bytes(path, maximum = 131_072)
        bytes = File.binread(path, maximum + 1) || "".b
        raise AdmissionError, "process metadata exceeds its observation bound" if bytes.bytesize > maximum

        bytes
      end

      def process_stat(directory)
        stat = bounded_bytes(File.join(directory, "stat"), 4096)
        parent = WorkerAdmission.proc_stat_field(stat, 1)
        ticks = WorkerAdmission.proc_stat_field(stat, 19)
        unless parent&.match?(/\A\d+\z/) && ticks&.match?(/\A\d+\z/)
          raise AdmissionError, "process identity is unknown"
        end
        { "parent" => Integer(parent, 10), "start_ticks" => Integer(ticks, 10) }
      end

      def process_snapshot(deadline)
        records = {}
        Dir.each_child(@proc_root) do |name|
          next unless name.match?(/\A[1-9][0-9]*\z/)
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline || records.size >= LIMIT
            raise AdmissionError, "process observation exceeded its finite bound"
          end
          records[Integer(name, 10)] = process_record(File.join(@proc_root, name))
        rescue Errno::ENOENT, Errno::ESRCH
          next # Processes can exit during a scan. Named identities are rechecked.
        end
        records
      end

      def process_record(directory)
        record = process_stat(directory)
        arguments = bounded_bytes(File.join(directory, "cmdline")).split("\0").reject(&:empty?)
        scripts = arguments.each_index.select do |index|
          arguments[index] == "bin/temporal_worker" || arguments[index].end_with?("/bin/temporal_worker")
        end
        return record if scripts.empty?
        raise AdmissionError, "ambiguous worker process arguments" unless scripts.one?

        index = scripts.first
        workspace = File.realpath(File.join(directory, "cwd"))
        script = File.expand_path(arguments[index], workspace)
        script = File.realpath(script) if File.exist?(script) || File.symlink?(script)
        raise AdmissionError, "worker script does not belong to its workspace" unless script == File.join(workspace, "bin/temporal_worker")

        mode = launch_mode(directory, arguments.drop(index + 1))
        record.merge("workspace" => workspace, "worker_roles" => mode == "both" ? Drain::ROLES : [ mode ])
      end

      def launch_mode(directory, arguments)
        variables = bounded_bytes(File.join(directory, "environ")).split("\0")
        modes = variables.select { |value| value.start_with?("#{MODE_KEY}=") }
        raise AdmissionError, "ambiguous worker launch environment" if modes.size > 1

        environment = modes.empty? ? {} : { MODE_KEY => modes.first.delete_prefix("#{MODE_KEY}=") }
        TemporalWorkerConfig.launch_mode(arguments, environment)
      rescue ArgumentError
        # The producer's error may include the raw environment value.
        raise AdmissionError, "worker launch mode or arguments disagree"
      end

      def supervisor_rows(status)
        raise AdmissionError, "supervisor status exceeds its observation bound" if status.bytesize > LIMIT

        lines = status.lines
        lines.shift if lines.first&.chomp&.match?(%r{\A/(?:[^\s/]+/)*tmux\z})
        raise AdmissionError, "unknown supervisor status format" unless lines.shift&.split == %w[PROCESS PID STATUS]

        rows = {}
        lines.each do |line|
          fields = line.split
          next if fields.empty?

          name, pid, state = fields
          unless fields.size == 3 && pid.match?(/\A\d+\z/) && pid.to_i.positive? && %w[running dead].include?(state) && !rows.key?(name)
            raise AdmissionError, "unknown supervisor process row"
          end
          rows[name] = [ pid.to_i, state ]
        end
        raise AdmissionError, "supervisor process rows are missing" if rows.empty?

        rows
      end

      def supervised_workers(rows, records)
        supervisors = {}
        Drain::ROLES.each do |role|
          row = rows["worker_#{role}"]
          next unless row

          pid, state = row
          raise AdmissionError, "supervisor worker process is not live" unless state == "running" && records.key?(pid)

          supervisors[role] = { "pid" => pid, "start_ticks" => records.fetch(pid).fetch("start_ticks") }
        end
        # Only the actual worker's launch mode can prove that one row covers both roles.
        supervisors = Drain::ROLES.to_h { |role| [ role, supervisors.values.first ] } if supervisors.size == 1
        [ supervisors, WorkerAdmission.supervisor_cohort(@workspace, supervisors, records) ]
      end
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-006
    class CohortCommand
      def self.run(arguments)
        options = {}
        parser = OptionParser.new do |cli|
          cli.on("--workspace PATH") { |path| options[:workspace] = path }
          cli.on("--controller-identity PID", Integer) { |pid| options[:controller] = pid }
          cli.on("--caller-pid PID", Integer) { |pid| options[:parent] = pid }
          cli.on("--reap-controller JSON") { |value| options[:reap] = value }
          cli.on("--originals-gone") { options[:originals] = true }
          cli.on("--journal") { options[:journal] = true }
          cli.on("--absent") { options[:absent] = true }
          cli.on("--marker-roles JSON") { |value| options[:markers] = value }
          cli.on("--ready-target SHA") { |value| options[:revision] = value }
          cli.on("--readiness-directory PATH") { |value| options[:directory] = value }
        end
        parser.parse!(arguments)
        raise AdmissionError, "invalid cohort arguments" unless arguments.empty?

        result = call(Cohort.new(options.fetch(:workspace)), options)
        puts JSON.generate(result)
        0
      rescue AdmissionError, SystemCallError, ArgumentError, KeyError, TypeError, JSON::ParserError, IOError, LoadError => error
        reason = error.is_a?(AdmissionError) ? error.message : error.class.name
        puts JSON.generate(status: "deferred", reason: reason)
        1
      end

      def self.call(cohort, options)
        return cohort.journal_context if options[:journal]
        return cohort.readiness_paths(JSON.parse(options[:markers]), options.fetch(:directory)) if options[:markers]
        return cohort.absent if options[:absent]
        return cohort.controller_identity(options[:controller], options.fetch(:parent)) if options[:controller]
        return cohort.reap_controller(JSON.parse(options[:reap])) if options[:reap]

        input = $stdin.read(Cohort::LIMIT + 1) || ""
        return cohort.original_cohort_gone(JSON.parse(input)) if options[:originals]

        workers = cohort.discover(input)
        cohort.verify_target(workers, options.fetch(:directory), options[:revision]) if options[:revision]
        workers
      end
    end
  end
end

exit Paid::WorkerAdmission::CohortCommand.run(ARGV) if $PROGRAM_NAME == __FILE__
