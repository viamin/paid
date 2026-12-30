# frozen_string_literal: true

require "digest"
require "open3"
require_relative "worker_admission_cohort"
require_relative "worker_admission_pidfd"

module Paid
  module WorkerAdmission
    # @spec TEMPORAL-ORCHESTRATION-028
    module RollingWorkerIdentity
      extend self

      def snapshot(paths)
        raise AdmissionError, "both poll and agent roles are required" unless paths.keys.sort == %w[agent poll]

        paths.to_h do |role, path|
          marker = metadata(path)
          worker = marker.fetch("admission")
          validate_identity(marker, worker)
          validate_gate(path, worker.fetch("admission_gate"))
          pool_check(worker.fetch("slot_pool"), role, worker.fetch("profiles").fetch(role))
          verify_process(worker)
          [ role, worker ]
        end
      end

      def pool_check(pool, role, profile)
        unless profile.is_a?(Hash) && profile.keys.sort == PROFILE_FIELDS && profile.values.all? { |count| positive_integer?(count) }
          raise AdmissionError, "worker slot profile is incomplete"
        end
        directory = pool.fetch("directory")
        info = File.stat(directory)
        unless File.realpath(directory) == directory && info.directory? && info.uid == Process.uid && (info.mode & 0o022).zero?
          raise AdmissionError, "unsafe shared pool directory"
        end

        counts = WorkerAdmission.slot_capacities(profile)
        identities = pool.fetch("identities").fetch(role)
        unless identities.is_a?(Hash) && identities.keys.sort == counts.keys.sort
          raise AdmissionError, "shared pool configuration identities are incomplete"
        end
        counts.each do |name, count|
          prefix = File.join(directory, "#{role}-#{name}")
          identity = identities.fetch(name)
          expected = inode(identity)
          manifest = WorkerAdmission.read_json("#{prefix}.capacity", private_file: true, expected_inode: expected, limit: 1_048_576)
          unless manifest.fetch("id") == identity.fetch("id") && manifest.fetch("capacity").eql?(count)
            raise AdmissionError, "shared pool configuration changed"
          end
          leases = manifest.fetch("leases")
          unless leases.is_a?(Array) && leases.length == count
            raise AdmissionError, "shared pool lease manifest is incomplete"
          end
          leases.each_with_index { |lease, index| file_identity("#{prefix}-#{index}.lock", lease) }
        end
      end

      def file_identity(path, expected)
        unless expected.is_a?(Array) && expected.size == 2 && expected.all? { |value| value.is_a?(Integer) && value >= 0 }
          raise AdmissionError, "file identity is malformed"
        end
        File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
          raise AdmissionError, "admission or pool file identity changed" unless private_inode(file) == expected
        end
      end

      private

      def metadata(path)
        WorkerAdmission.read_json(path, private_file: true)
      end

      def private_inode(file)
        info = file.stat
        unless info.file? && info.uid == Process.uid && (info.mode & 0o077).zero?
          raise AdmissionError, "worker admission gate is unsafe"
        end
        [ info.dev, info.ino ]
      end

      def inode(identity)
        values = identity.values_at("device", "inode")
        unless values.all? { |value| value.is_a?(Integer) && value >= 0 }
          raise AdmissionError, "file identity is malformed"
        end
        values
      end

      def validate_gate(path, gate)
        resolved = File.join(File.realpath(File.dirname(path)), File.basename(path))
        raise AdmissionError, "readiness path is not the worker admission gate" unless gate.fetch("readiness_file") == resolved

        file_identity(WorkerAdmission.lock_path(path), inode(gate))
      end

      def positive_integer?(value)
        value.is_a?(Integer) && value.positive?
      end

      def validate_identity(marker, worker)
        unless worker.is_a?(Hash) && worker["protocol"].eql?(PROTOCOL) && worker["scope"] == SCOPE &&
            worker["slot_pool"].is_a?(Hash) && worker["slot_pool"]["protocol"].eql?(2)
          raise AdmissionError, "legacy worker requires a one-time drained upgrade before rolling"
        end
        unless marker["pid"].eql?(worker["pid"]) && marker["revision"] == worker["revision"]
          raise AdmissionError, "readiness and worker identity disagree"
        end
        unless worker["revision"].to_s.match?(/\A[0-9a-f]{40}\z/) && worker["service_identity"].to_s.match?(/\A[0-9a-f]{64}\z/) &&
            worker["deployment_revision"].is_a?(String) && !worker["deployment_revision"].empty?
          raise AdmissionError, "worker source or service identity is incomplete"
        end
        unless worker["boot_id"].to_s.match?(/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i)
          raise AdmissionError, "invalid worker boot identity"
        end
        unless positive_integer?(worker["pid"]) && positive_integer?(worker["process_start_ticks"])
          raise AdmissionError, "invalid worker process identity"
        end
      end

      def inspect_process(pid)
        return if WorkerAdmission.proc_stat_field(File.read("/proc/#{pid}/stat"), 0) == "Z"

        WorkerAdmission.process_identity(pid)
      rescue Errno::ENOENT, Errno::ESRCH
        nil
      end

      def process_identity(worker)
        { "start_ticks" => worker.fetch("process_start_ticks"), "workspace" => worker.fetch("workspace") }
      end

      def verify_process(worker)
        unless inspect_process(worker.fetch("pid")) == process_identity(worker)
          raise AdmissionError, "worker process identity changed"
        end
      end

      def live?(worker)
        begin
          actual = inspect_process(worker.fetch("pid"))
        rescue AdmissionError
          # A process losing its command line during shutdown can still be alive.
          return true
        end
        return false unless actual
        raise AdmissionError, "worker PID was reused or its source changed" unless actual == process_identity(worker)

        true
      end

      def stop_process(worker)
        handle = Pidfd.open(worker.fetch("pid"))
        verify_process(worker)
        Pidfd.send_signal(handle, "TERM")
      ensure
        handle&.close
      end

      # A terminated worker can still have a /proc entry until its parent
      # reaps it. Drained maintenance requires the exact instance to be gone.
      def original_present?(worker)
        WorkerAdmission.start_ticks(worker.fetch("pid")) == worker.fetch("process_start_ticks")
      rescue Errno::ENOENT, Errno::ESRCH
        false
      end

      def check_cohort(workers)
        Cohort.new(workers.first.fetch("workspace")).verify_coverage(workers)
      end

      def check_services(old, replacement)
        identities = (old.values + replacement.values).map { |worker| worker.fetch("service_identity") }
        unless identities.first && identities.uniq.one?
          raise AdmissionError, "workers do not share operating databases and Temporal queues"
        end
      end

      def check_source(worker, deadline)
        revision = worker.fetch("revision")
        clean = "development:#{revision}:#{Digest::SHA256.hexdigest("")}"
        root = worker.fetch("workspace")
        unless worker.fetch("deployment_revision") == clean && git(root, deadline, "rev-parse", "HEAD") == revision &&
            git(root, deadline, "status", "--porcelain", "--untracked-files=normal").empty?
          raise AdmissionError, "replacement source must remain a clean, fixed revision"
        end
      end

      def git(root, deadline, *arguments)
        timeout = [ 5, deadline - monotonic ].min
        raise AdmissionError, "observation budget expired before source validation" unless timeout.positive?

        environment = ENV.keys.grep(/\AGIT_/).to_h { |key| [ key, nil ] }
        output, status = Open3.capture2(environment, "timeout", "--kill-after=1s", "#{timeout}s", "git", "-C", root, *arguments, err: File::NULL)
        raise AdmissionError, "worker source validation failed" unless status.success?

        output.strip
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
