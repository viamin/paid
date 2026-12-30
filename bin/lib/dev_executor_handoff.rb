# frozen_string_literal: true

require_relative "dev_executor_launch"
require_relative "dev_executor_supervisor"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016 DEVELOPMENT-ENVIRONMENT-UPDATE-017
  class DevExecutorHandoff
    include WorkerAdmission::RollingWorkerIdentity
    include WorkerAdmission::RollingWorkerFences
    include DevExecutorLaunch

    Error = WorkerAdmission::AdmissionError
    MODES = %w[prepare drain launch-plan finish recover abort].freeze
    PHASES = %w[preparing prepared stopped launching verified complete aborted].freeze
    MANAGED = %w[generation target source new_readiness].freeze

    def initialize(root, environment: ENV, timeout: 120)
      @root = File.realpath(root)
      @directory = File.join(@root, "tmp/dev-worker-generations")
      @journal = File.join(@directory, "executor-transition.json")
      @current = File.join(@directory, "current.json")
      @unset = DevWorkerGenerations::ENVIRONMENT_OVERRIDES + ROLE_OVERRIDES + environment.keys.grep(/\AGIT_/).sort
      @environment = environment.to_h.merge(@unset.to_h { |key| [ key, nil ] })
      @supervisor = DevExecutorSupervisor.new(@root, environment: @environment)
      @maintenance = DevWorkerMaintenance.new(@root, File.expand_path(environment.fetch("TMPDIR", "/tmp")), timeout:)
    end

    def run(mode, preservation_signature: nil, **options)
      raise Error, "unknown executor operation" unless MODES.include?(mode)
      raise Error, "preservation checkpoints require finish" if preservation_signature && mode != "finish"
      if mode != "prepare" && options.any?
        raise Error, "recovery uses only the recorded target; target arguments require prepare"
      end

      DevWorkerGenerations.private_directory(@directory)
      WorkerAdmission.with_controller_lock(File.join(@directory, "update.lock")) do
        @preflight = nil
        return prepare(options) if mode == "prepare"

        @state = metadata(@journal)
        unless @state["protocol"].eql?(1) && @state["kind"] == "accepted-executor" && PHASES.include?(phase)
          raise Error, "unsupported executor transition journal or phase"
        end
        case mode
        when "drain" then drain
        when "launch-plan" then launch_plan
        when "finish" then finish(preservation_signature)
        when "recover" then recover
        when "abort" then abort
        end
      end
    end

    private

    def phase = @state.fetch("phase")
    def target = @state.fetch("target")
    def readiness = @state.fetch("readiness")
    def primary_signature = DevWorkerSnapshot.new(@root).inputs.first
    def worker_paths(directory) = WorkerAdmission::RollingWorkerHandoff.readiness_paths(directory)
    def preflight = @preflight ||= DevExecutorPreflight.new(@root, @state, environment: @environment)
    def retired_path = File.join(@directory, "retired-executor-#{generation}.json")

    def save(next_phase)
      @state["phase"] = next_phase
      WorkerAdmission.write_json(@journal, @state)
      @state
    end

    def prepare(options)
      raise Error, "an executor transition already owns this workspace" if present?(@journal)
      unless %i[target revision readiness verification].all? { |key| options[key] }
        raise Error, "prepare requires the target, revision, readiness and verification"
      end

      @state = { "protocol" => 1, "kind" => "accepted-executor", "generation" => SecureRandom.uuid,
                 "target" => File.realpath(options.fetch(:target)), "revision" => options.fetch(:revision),
                 "readiness" => File.expand_path(options.fetch(:readiness)), "verification" => File.expand_path(options.fetch(:verification)) }
      preflight.validate_target
      @state["primary_signature"] = primary_signature
      preflight.verify_evidence
      @state["old"], @state["primary_processes"] = @supervisor.operating_snapshot
      current = metadata(@current)
      @state["managed_generation"] = MANAGED.to_h { |key| [ key, current[key] ] }
      configure_target
      preflight.validate_target
      verify_requests(gates)
      save("preparing")
      reserve
    end

    def validate_bound(idle: false, signature: @state.fetch("primary_signature"))
      preflight.validate_target
      raise Error, "editing source changed during the executor transition" unless primary_signature == signature

      settings = @state.fetch("environment")
      raise Error, "recorded executor environment changed" unless settings == target_environment(settings)

      preflight.verify_configuration
      preflight.verify_evidence
      preflight.preflight(idle:)
    end

    def gates
      [ "", "-both", "-agent", "-poll" ].to_h do |suffix|
        [ suffix, File.join(readiness, "paid-worker-ready-temporal_worker#{suffix}") ]
      end
    end

    def reserve
      WorkerAdmission.with_controller_lock(File.join(pool, "rolling-controller.lock")) do
        claim_pool
        DevWorkerGenerations.private_directory(readiness)
        fence(gates)
      end
      save("prepared")
    end

    def release
      WorkerAdmission.with_controller_lock(File.join(pool, "rolling-controller.lock")) do
        pool_owner
        verify_requests(gates)
        gates.each_value do |path|
          file = WorkerAdmission.request_path(path)
          File.unlink(file) if present?(file)
        end
        release_pool
      end
    end

    def recover
      return finish(nil) if %w[launching verified complete].include?(phase)

      validate_bound
      phase == "preparing" ? reserve : @state
    end

    def drain
      raise Error, "executor transition cannot drain in this phase" unless %w[prepared stopped].include?(phase)

      validate_bound(idle: true)
      current = validate_generation
      result = @maintenance.drain(current) do
        validate_bound(idle: true)
        validate_generation
      end
      result == 4 ? save("stopped") : @state
    end

    def original_generation?(current)
      @state.fetch("managed_generation").all? { |key, value| current[key] == value }
    end

    def validate_generation
      current = metadata(@current)
      unless %w[active maintenance stopped].include?(current["phase"]) && original_generation?(current)
        raise Error, "recorded original generation changed"
      end
      if current["phase"] != "active" && current["maintenance_snapshots"] != old
        raise Error, "recorded maintenance cohort changed"
      end
      if !current["stop_requested"]&.any? && current["phase"] != "stopped" && snapshot(worker_paths(current.fetch("new_readiness"))) != old
        raise Error, "original worker instances changed before stop"
      end
      current
    end

    def verify_originals_gone
      current = metadata(@current) if present?(@current)
      archived = metadata(retired_path) if present?(retired_path)
      current = archived if !current || current == retirement_marker
      raise Error, "retired generation evidence changed" if archived && archived != current
      raise Error, "managed retirement is not verified" unless current

      unless current["phase"] == "stopped" && current["maintenance_snapshots"] == old && original_generation?(current)
        raise Error, "managed retirement is not verified"
      end
      @supervisor.verify_absence(@state)
      current
    end

    def abort
      current = metadata(@current)
      unless %w[preparing prepared].include?(phase) && %w[active maintenance].include?(current["phase"]) &&
          !current["stop_requested"]&.any? && original_generation?(current) && !@supervisor.runtime_present?(target)
        raise Error, "only a verified pre-stop transition can abort"
      end
      raise Error, "original workers changed before abort" unless snapshot(worker_paths(current.fetch("new_readiness"))) == old

      if current["phase"] == "maintenance"
        verify_aborted_drain(current)
        WorkerAdmission.write_json(@current, current.merge("phase" => "active"))
      end
      release
      @state["phase"] = "aborted"
      WorkerAdmission.write_json(File.join(@directory, "executor-aborted-#{generation}.json"), @state)
      File.unlink(@journal)
      @state
    end

    def verify_aborted_drain(current)
      source = current.fetch("source")
      revision = current.fetch("target")
      processes = old.transform_values { |worker| { "pid" => worker.fetch("pid"), "start_ticks" => worker.fetch("process_start_ticks") } }
      drain = WorkerAdmission::Drain.new(source, worker_paths(current.fetch("new_readiness")), revision, processes)
      drain.serialize
      record = metadata(drain.journal)
      unless record["phase"] == "aborted" && record["update_phase"] == "draining" &&
          record["workspace"] == source && record["target_revision"] == revision && drain.request_paths.none? { |path| present?(path) }
        raise Error, "pre-stop drain has not safely aborted"
      end
    ensure
      drain&.close
    end

    def finish(signature)
      raise Error, "preservation signature must be an exact SHA256" if signature && !/\A[0-9a-f]{64}\z/.match?(signature)
      return @state if phase == "complete"
      raise Error, "executor bootstrap has not been requested" unless %w[launching verified].include?(phase)

      if signature
        checkpoint = @state["source_preservation"]
        if checkpoint && (!checkpoint.is_a?(Hash) || checkpoint["signature"] != signature)
          raise Error, "recorded preservation checkpoint changed"
        end
        preflight.verify_shared_dependencies
      end
      validate_bound(signature: signature || @state.fetch("primary_signature"))
      stopped = verify_originals_gone
      actual = @supervisor.verify_target(@state)
      if (phase == "verified" || @state.key?("target_observation")) && actual != @state["target_observation"]
        raise Error, "recorded executor target instances changed"
      end
      if signature
        raise Error, "editing source changed during checkpoint verification" unless primary_signature == signature

        @state["source_preservation"] ||= { "signature" => signature, "acknowledged_at" => Time.now.utc.iso8601(6) }
      end
      @state["target_observation"] = actual
      save("verified")
      archive_generation(stopped)
      release
      @state["completed_at"] = Time.now.utc.iso8601(6)
      save("complete")
    end

    def retirement_marker
      { "phase" => "retired_executor", "generation" => generation, "executor_transition" => @journal }
    end

    def archive_generation(stopped)
      current = metadata(@current) if present?(@current)
      if current && current != stopped && current != retirement_marker
        raise Error, "managed retirement changed during target verification"
      end
      if present?(retired_path)
        raise Error, "retired generation evidence changed" unless metadata(retired_path) == stopped
      else
        WorkerAdmission.write_json(retired_path, stopped)
      end
      WorkerAdmission.write_json(@current, retirement_marker) unless current == retirement_marker
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    options = {}
    parser = OptionParser.new do |cli|
      cli.on("--workspace PATH") { |path| options[:root] = path }
      cli.on("--mode MODE", Paid::DevExecutorHandoff::MODES) { |mode| options[:mode] = mode }
      cli.on("--target-workspace PATH") { |path| options[:target] = path }
      cli.on("--revision SHA") { |revision| options[:revision] = revision }
      cli.on("--readiness PATH") { |path| options[:readiness] = path }
      cli.on("--verification PATH") { |path| options[:verification] = path }
      cli.on("--preservation-signature SHA256") { |signature| options[:preservation_signature] = signature }
    end
    parser.parse!
    raise OptionParser::MissingArgument, "workspace and mode" unless options[:root] && options[:mode] && ARGV.empty?

    controller = Paid::DevExecutorHandoff.new(options.delete(:root))
    puts JSON.generate(controller.run(options.delete(:mode), **options))
  rescue OptionParser::ParseError
    warn parser
    exit 2
  rescue StandardError => error
    known = [ Paid::WorkerAdmission::AdmissionError, Paid::DevWorkerSnapshot::Error ]
    reason = known.include?(error.class) ? error.message : error.class.name
    warn JSON.generate(status: "deferred", reason:)
    exit 1
  end
end
