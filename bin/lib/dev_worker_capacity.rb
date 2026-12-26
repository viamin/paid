# frozen_string_literal: true

require "open3"
require_relative "worker_admission_drain"
require_relative "../../lib/paid/temporal_worker_config"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
  module DevWorkerCapacity
    module_function

    def check_memory(proc_root = "/proc", cgroup = "/sys/fs/cgroup")
      entry = File.foreach(File.join(proc_root, "meminfo")).find { |line| line.start_with?("MemAvailable:") }
      raise WorkerAdmission::AdmissionError, "available memory is unknown" unless entry

      available = Integer(entry.split.fetch(1), 10) * 1024
      limit_path = File.join(cgroup, "memory.max")
      if File.exist?(limit_path)
        limit = File.read(limit_path).strip
        unless limit == "max"
          used = Integer(File.read(File.join(cgroup, "memory.current")), 10)
          available = [ available, Integer(limit, 10) - used ].min
        end
      end
      if available < 2 * 1024**3
        raise WorkerAdmission::AdmissionError, "replacement boot requires at least two GiB of available memory"
      end
    end

    def check_database(connection, profiles, configured)
      required = %w[poll agent].sum do |role|
        profile = profiles.fetch(role)
        slots = profile.fetch("activity_slots")
        local = profile.fetch("local_activity_slots")
        minimum = TemporalWorkerConfig.min_required_db_pool(worker_mode: role,
          agent_activity_slots: slots, agent_local_activity_slots: local,
          poll_activity_slots: slots, poll_local_activity_slots: local)
        [ configured, minimum ].max
      end
      maximum = Integer(connection.select_value("SHOW max_connections"))
      reserved = Integer(connection.select_value(
        "SELECT sum(setting::int) FROM pg_settings WHERE name IN ('superuser_reserved_connections', 'reserved_connections')"
      ))
      used = Integer(connection.select_value("SELECT count(*) FROM pg_stat_activity"))
      if maximum - reserved - used < required
        raise WorkerAdmission::AdmissionError, "replacement database connection headroom is insufficient"
      end
    end

    def check_database_headroom(root, workers)
      profiles = %w[poll agent].to_h { |role| [ role, workers.fetch(role).fetch("profiles").fetch(role) ] }
      script = File.join(root, "bin/lib/dev_worker_capacity.rb")
      output, status = Open3.capture2("timeout", "--kill-after=2s", "60s", "bin/rails", "runner", script,
        JSON.generate(profiles), chdir: root, err: File::NULL)
      raise WorkerAdmission::AdmissionError, "replacement database capacity check failed" unless status.success?

      case output.lines.last&.strip
      when "worker_capacity:available" then true
      when "worker_capacity:insufficient"
        raise WorkerAdmission::AdmissionError, "replacement database connection headroom is insufficient"
      else
        raise WorkerAdmission::AdmissionError, "replacement database connection headroom is unknown"
      end
    end

    def run(profiles)
      configured = Integer(ENV.fetch("DB_POOL", ENV.fetch("RAILS_MAX_THREADS", "20")))
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        check_database(connection, profiles, configured)
      end
      "worker_capacity:available"
    rescue WorkerAdmission::AdmissionError
      "worker_capacity:insufficient"
    end
  end
end

if File.expand_path($PROGRAM_NAME) == __FILE__
  puts Paid::DevWorkerCapacity.run(JSON.parse(ARGV.fetch(0)))
end
