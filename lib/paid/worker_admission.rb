# frozen_string_literal: true

require "securerandom"

module Paid
  module WorkerAdmission
    PROTOCOL = 1
    SCOPE = "paid-workflow-and-remote-activity"
    PROFILE_FIELDS = %w[activity_slots activity_task_polls local_activity_slots workflow_slots workflow_task_polls].freeze
    ROLE_SETS = [ [ "agent" ], [ "poll" ], [ "agent", "poll" ] ].freeze
    NONSTICKY_POLL_RATIO = 0.2

    module_function

    def slot_capacities(profile)
      polls = Integer(profile.fetch("workflow_task_polls"))
      nonsticky = [ (polls * NONSTICKY_POLL_RATIO).floor, 1 ].max
      {
        "workflow" => profile.fetch("workflow_slots"), "activity" => profile.fetch("activity_slots"),
        "local" => profile.fetch("local_activity_slots"),
        "workflow-nonsticky-poll" => nonsticky,
        "workflow-sticky-poll" => [ polls - nonsticky, 1 ].max,
        "activity-poll" => profile.fetch("activity_task_polls")
      }
    end

    def lock_path(readiness_file)
      "#{readiness_file}.admission.lock"
    end

    def request_path(readiness_file)
      "#{readiness_file}.admission.request"
    end

    def gate_identity(readiness_file)
      path = File.join(File.realpath(File.dirname(File.expand_path(readiness_file))), File.basename(readiness_file))
      File.open(lock_path(path), File::RDWR | File::CREAT | File::NOFOLLOW | File::NONBLOCK, 0o600) do |file|
        info = file.stat
        unless info.file? && info.uid == Process.uid && (info.mode & 0o077).zero?
          raise ArgumentError, "unsafe admission gate"
        end
        { "readiness_file" => path, "device" => info.dev, "inode" => info.ino }.freeze
      end
    end

    # Capture once at worker boot, before readiness is published. A later
    # checkout or changing environment cannot rewrite this process identity.
    # @spec TEMPORAL-ORCHESTRATION-021
    def boot_identity(workspace:, revision:, profiles:, slot_pool_directory: nil, deployment_revision: nil, service_identity: nil, readiness_file: nil, slot_pool_identity: nil)
      raise ArgumentError, "unknown boot revision" unless revision.to_s.match?(/\A[0-9a-f]{40}\z/)
      raise ArgumentError, "unknown worker roles" unless ROLE_SETS.include?(profiles.keys.sort)

      normalized_profiles = profiles.transform_values do |profile|
        raise ArgumentError, "incomplete worker profile" unless profile.keys.sort == PROFILE_FIELDS

        profile.transform_values do |value|
          Integer(value).tap { |count| raise ArgumentError, "worker profile must be positive" unless count.positive? }
        end.freeze
      end.freeze

      identity = {
        "protocol" => PROTOCOL,
        "scope" => SCOPE,
        "boot_id" => SecureRandom.uuid.freeze,
        "pid" => Process.pid,
        "process_start_ticks" => process_start_ticks,
        "workspace" => File.realpath(workspace).freeze,
        "revision" => revision.dup.freeze,
        "profiles" => normalized_profiles
      }
      if slot_pool_directory
        raise ArgumentError, "shared pool and gate identities required" unless slot_pool_identity && readiness_file

        identity["slot_pool"] = slot_pool_identity
        identity["admission_gate"] = gate_identity(readiness_file)
        identity["deployment_revision"] = deployment_revision
        identity["service_identity"] = service_identity
      end
      identity.freeze
    end

    def process_start_ticks
      # /proc stat's comm field may contain spaces or parentheses. Fields
      # after its final ')' begin with field 3; starttime is field 22.
      ticks = proc_stat_field(File.read("/proc/self/stat"), 19)
      raise ArgumentError, "unknown process start identity" unless ticks&.match?(/\A\d+\z/)

      Integer(ticks)
    end

    # Same namespace init for every SDK generation, new identity after restart.
    # @spec TEMPORAL-ORCHESTRATION-031
    def slot_pool_directory(workspace:, environment: ENV)
      return environment.fetch("PAID_WORKER_SLOT_POOL_DIRECTORY") if environment.key?("PAID_WORKER_SLOT_POOL_DIRECTORY")

      boot = File.read("/proc/sys/kernel/random/boot_id").strip
      raise ArgumentError, "unknown kernel boot identity" unless boot.match?(/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/)

      ticks = proc_stat_field(File.read("/proc/1/stat"), 19)
      raise ArgumentError, "unknown namespace init identity" unless ticks&.match?(/\A\d+\z/)

      File.join(workspace, "tmp/worker-slot-pools", "#{boot}-#{ticks}")
    end

    def proc_stat_field(stat, index)
      closing = stat.rindex(")")
      stat[(closing + 2)..].to_s.split[index] if closing
    end
  end
end
