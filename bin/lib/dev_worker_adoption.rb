# frozen_string_literal: true

require "time"
require_relative "dev_worker_supervisor"
require_relative "rolling_worker_handoff"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008 DEVELOPMENT-ENVIRONMENT-UPDATE-021
  class DevWorkerAdoption
    include WorkerAdmission::RollingWorkerIdentity

    Error = WorkerAdmission::AdmissionError
    PENDING = [ "awaiting_readiness", nil ].freeze

    def initialize(root, readiness, timeout:)
      @root = File.realpath(root)
      @journal = File.join(@root, "tmp/dev-worker-generations/current.json")
      @marker = File.join(readiness, "paid-worker-ready-jobs")
      @timeout = timeout
    end

    def adopt(state)
      deadline = monotonic + @timeout
      loop do
        status, receipt = observe(state)
        previous = state.fetch("good_job_adoption", {})
        raise Error, "malformed GoodJob adoption metadata" unless previous.is_a?(Hash)

        record = adoption_record(state.fetch("target"), status, receipt, previous)
        state["good_job_adoption"] = record
        WorkerAdmission.write_json(@journal, state)
        return true if record["status"] == "adopted"
        return false if %w[legacy_worker database_or_limits_changed].include?(record["status"]) || monotonic >= deadline

        sleep [ 0.2, [ deadline - monotonic, 0 ].max ].min
      end
    end

    def observe(state)
      marker = metadata(@marker)
      receipt = marker["good_job_source"]
      return [ "legacy_worker", nil ] unless receipt.is_a?(Hash) && receipt["protocol"].eql?(1)

      pid = marker.fetch("pid")
      return PENDING unless positive_integer?(pid) && current_process?(pid, receipt)
      age = Time.now.utc - Time.iso8601(marker.fetch("heartbeat_at"))
      digest = receipt.fetch("receipt_digest")
      return PENDING unless age.between?(0, 90) && digest.is_a?(String) && digest.match?(/\A[0-9a-f]{64}\z/)

      receipt = receipt.merge("pid" => pid)
      unless receipt.fetch("source") == state.fetch("source") && marker["revision"] == state.fetch("target")
        return [ "awaiting_source", receipt ]
      end
      check_source({ "workspace" => receipt.fetch("source"), "revision" => state.fetch("target"),
                     "deployment_revision" => receipt.fetch("deployment_revision") }, monotonic + 5)
      [ "adopted", receipt ]
    rescue SystemCallError, ArgumentError, TypeError, KeyError, JSON::ParserError, Error
      PENDING
    end

    def update_primary(state)
      receipt = state.fetch("good_job_adoption", {})
      unless state["phase"] == "adopted" && !state["local_snapshot"] && receipt.is_a?(Hash) && receipt["status"] == "adopted" &&
          receipt["target"] == state.fetch("target")
        raise Error, "primary update requires completed GoodJob adoption for the target"
      end
      current = snapshot(WorkerAdmission::RollingWorkerHandoff.readiness_paths(state.fetch("new_readiness")))
      current.each_value do |worker|
        unless worker.fetch("revision") == state.fetch("target") && worker.fetch("workspace") == state.fetch("source")
          raise Error, "adopted generation revision changed or source differs"
        end

        check_source(worker, monotonic + 5)
      end
      # All old processes must have left the mutable checkout before it moves.
      unless command("git", "status", "--porcelain", "--untracked-files=normal").empty?
        raise Error, "primary checkout changed during handoff; preserve edits and retry"
      end
      command("git", "merge", "--ff-only", state.fetch("target"))
      command("bin/rails", "prompts:sync_defaults", timeout: 60)
      restart_web
    end

    private

    def current_process?(pid, receipt)
      directory = "/proc/#{pid}"
      return false unless File.stat(directory).uid == Process.uid
      return false unless receipt.fetch("boot_id") == File.read("/proc/sys/kernel/random/boot_id").strip

      stat = File.read(File.join(directory, "stat"))
      return false if WorkerAdmission.proc_stat_field(stat, 0) == "Z"

      ticks = WorkerAdmission.proc_stat_field(stat, 19)
      return false unless ticks&.match?(/\A\d+\z/) && ticks == receipt.fetch("process_start")

      source = File.realpath(File.join(directory, "cwd"))
      return false unless source == receipt.fetch("source")

      arguments = File.binread(File.join(directory, "cmdline"), 131_073).to_s
      return false if arguments.bytesize > 131_072
      return false if (arguments.split("\0") & [ "bin/jobs", File.join(source, "bin/jobs") ]).empty?

      WorkerAdmission.start_ticks(pid).to_s == ticks
    end

    def adoption_record(target, status, receipt, previous)
      digest = previous["receipt_digest"]
      process = previous["process"]
      if receipt
        identity = receipt.values_at("pid", "process_start", "boot_id").join(":")
        if digest && process == identity && digest != receipt.fetch("receipt_digest")
          status = "database_or_limits_changed"
        else
          digest = receipt.fetch("receipt_digest")
        end
        process = identity
      end
      { "target" => target, "status" => status, "receipt_digest" => digest, "process" => process }
    end

    def restart_web
      supervisor = DevWorkerSupervisor.new(@root)
      socket = ENV.fetch("OVERMIND_SOCKET", File.join(@root, ".overmind.sock"))
      command("overmind", "restart", "--socket", socket, "web")
      deadline = monotonic + @timeout
      while monotonic < deadline
        status = command("overmind", "status", "--socket", socket, timeout: 5)
        return if supervisor.web_running?(status)

        sleep 0.2
      end
      raise Error, "control-plane services did not become running after restart"
    end

    def command(*arguments, timeout: 30)
      output, status = Open3.capture2("timeout", "--kill-after=2s", "#{timeout}s", *arguments, chdir: @root, err: File::NULL)
      raise Error, "generation operation failed: #{arguments.first}" unless status.success?

      output.strip
    end
  end
end
