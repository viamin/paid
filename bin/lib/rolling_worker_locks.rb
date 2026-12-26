# frozen_string_literal: true

require "tempfile"
require_relative "worker_admission_drain"

module Paid
  module WorkerAdmission
    # @spec TEMPORAL-ORCHESTRATION-028
    class RollingWorkerLocks
      def quiescent?(pid, deadline)
        process = "/proc/#{pid}"
        %w[pid mnt].each do |namespace|
          unless File.identical?("#{process}/ns/#{namespace}", "/proc/self/ns/#{namespace}")
            raise AdmissionError, "kernel lock namespace differs"
          end
        end
        verify_control
        stable = nil
        loop do
          check_deadline(deadline)
          entries = inventory(process)
          return false if shared_lock?(entries, deadline)

          if entries == inventory(process)
            return true if stable == entries

            stable = entries
          else
            stable = nil
            sleep 0.02
          end
        rescue Errno::ENOENT
          # A permit closed during observation. Start over with a fresh inventory.
          stable = nil
          sleep 0.02
        end
      rescue SystemCallError
        raise AdmissionError, "kernel lock visibility is unavailable"
      end

      def descriptor_locks(path)
        raw = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) { |file| file.read(65_537).to_s }
        unless raw.bytesize <= 65_536 && raw.ascii_only? && raw.end_with?("\n")
          raise AdmissionError, "kernel descriptor record is incomplete"
        end

        lines = raw.lines
        fields = lines.filter_map do |line|
          key, value = line.split(":", 2)
          [ key, value ] if %w[pos flags mnt_id ino].include?(key)
        end.to_h
        %w[pos mnt_id ino].each { |key| Integer(fields.fetch(key), 10) }
        Integer(fields.fetch("flags"), 8)
        inode = Integer(fields.fetch("ino"), 10)
        lines.filter_map { |line| parse_lock(line, inode) if line.start_with?("lock:") }
      rescue KeyError, ArgumentError, TypeError
        raise AdmissionError, "kernel descriptor record is malformed"
      end

      private

      def parse_lock(line, inode)
        parts = line.split
        _, number, kind, type, mode, owner, identity, first, last = parts
        unless parts.size == 9 && number.match?(/\A\d+:\z/) && %w[FLOCK POSIX OFDLCK ACCESS LEASE DELEG].include?(kind)
          raise ArgumentError
        end
        major, minor, file_inode = identity.split(":", -1)
        raise ArgumentError unless identity.count(":") == 2

        file_inode = Integer(file_inode, 10)
        if kind == "FLOCK" && (type != "ADVISORY" || !%w[READ WRITE].include?(mode) || first != "0" || last != "EOF" || file_inode != inode)
          raise ArgumentError
        end
        [ kind, mode, Integer(owner, 10), Integer(major, 16), Integer(minor, 16), file_inode ]
      end

      def verify_control
        Tempfile.create("paid-lock") do |file|
          File.unlink(file.path)
          file.flock(File::LOCK_SH | File::LOCK_NB)
          stat = file.stat
          expected = [ "FLOCK", "READ", Process.pid, stat.dev_major, stat.dev_minor, stat.ino ]
          unless descriptor_locks("/proc/self/fdinfo/#{file.fileno}") == [ expected ]
            raise AdmissionError, "kernel shared-lock control is not visible"
          end
        end
      end

      def inventory(process)
        directory = "#{process}/fdinfo"
        names = Dir.open(directory) do |entries|
          names = entries.children
          names.delete(entries.fileno.to_s) if process == "/proc/#{Process.pid}"
          names
        end
        if names.empty? || names.any? { |name| !name.match?(/\A[0-9]+\z/) }
          raise AdmissionError, "kernel descriptor inventory is unavailable"
        end
        names.sort.map { |name| File.join(directory, name) }
      end

      def shared_lock?(entries, deadline)
        entries.any? do |path|
          check_deadline(deadline)
          descriptor_locks(path).any? { |kind, mode| kind == "FLOCK" && mode == "READ" }
        end
      end

      def check_deadline(deadline)
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          raise AdmissionError, "kernel lock observation budget expired"
        end
      end
    end
  end
end
