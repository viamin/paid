# frozen_string_literal: true

require_relative "dev_worker_snapshot"
require_relative "rolling_worker_handoff"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011 DEVELOPMENT-ENVIRONMENT-UPDATE-012 DEVELOPMENT-ENVIRONMENT-UPDATE-020
  class DevWorkerGenerationSnapshot
    include WorkerAdmission::RollingWorkerIdentity

    Error = WorkerAdmission::AdmissionError
    Handoff = WorkerAdmission::RollingWorkerHandoff
    RESTRICTED = %w[app/temporal/workflows/ config/ db/ Gemfile package.json yarn.lock].freeze
    COMPATIBLE = %w[app/services/ app/models/ app/jobs/ app/controllers/ app/views/ app/helpers/ app/assets/
                    app/javascript/ app/temporal/activities/ spec/ docs/ formal/].freeze
    CONTROLLERS = %w[.dockerignore bin/dev-update bin/lib/dev_local_updates.rb bin/lib/dev_worker_generations.rb
                     bin/lib/dev_worker_generation_snapshot.rb bin/lib/dev_worker_comment_migration.rb
                     bin/lib/dev_worker_snapshot.rb bin/jobs
                     bin/lib/dev_worker_supervisor.rb bin/lib/dev_worker_capacity.rb
                     bin/lib/dev_worker_signing.rb bin/lib/dev_worker_launch.rb
                     bin/lib/dev_worker_adoption.rb bin/lib/dev_worker_maintenance.rb
                     lib/paid/good_job_worker/source_adoption.rb].freeze

    def self.compatible?(paths)
      paths.all? { |path| !path.include?("\n") && (CONTROLLERS.include?(path) || path.start_with?(*COMPATIBLE)) }
    end

    def initialize(root, readiness, timeout:)
      @root = File.realpath(root)
      @initial_readiness = readiness
      @directory = File.join(@root, "tmp/dev-worker-generations")
      @journal = File.join(@directory, "current.json")
      @timeout = timeout
      @source = DevWorkerSnapshot.new(@root)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024
    def prepare(previous, local_only:, revision: nil)
      verify_primary(local_only)
      if revision && !previous&.fetch("local_snapshot", false)
        raise Error, "pinned snapshots require an active immutable local generation"
      end
      readiness = previous ? previous.fetch("new_readiness") : @initial_readiness
      original = snapshot(Handoff.readiness_paths(readiness))
      check_cohort(original.values)
      original.each_value { |worker| check_source(worker, monotonic + 5) } if previous
      pool = original.fetch("agent").fetch("slot_pool").fetch("directory")
      unless original.values.all? { |worker| worker.fetch("slot_pool").fetch("directory") == pool }
        raise Error, "old roles do not share one slot pool"
      end

      primary_head = require_descendant(revision, original) if revision
      unless previous
        pending = @source.inputs.last.keys
        verify_baseline(changes(original, primary_git("rev-parse", "HEAD")) | pending)
      end

      # Check supervisor ownership and capacity before freezing the checkout.
      yield original
      unless snapshot(Handoff.readiness_paths(readiness)) == original
        raise Error, "original worker cohort changed during snapshot preflight"
      end
      generation = File.join(@directory, SecureRandom.hex(16))
      Dir.mkdir(generation, 0o700)
      destination = File.join(generation, "source")
      receipt = revision ? @source.capture_commit(destination, revision) : @source.capture(destination)
      begin
        if primary_head && primary_git("rev-parse", "HEAD") != primary_head
          raise Error, "primary checkout moved during the pinned snapshot capture"
        end
        paths = changes(original, receipt.fetch("revision"))
        if previous
          raise Error, "local snapshot changes require drained maintenance" unless self.class.compatible?(paths)
        else
          verify_baseline(paths)
        end
        if previous && paths.empty?
          discard(destination)
          return
        end
        state = {
          "phase" => previous ? "starting" : "bootstrap_starting",
          "target" => receipt.fetch("revision"), "old_revision" => original.fetch("agent").fetch("revision"),
          "old_readiness" => readiness, "new_readiness" => generation, "source" => destination,
          "handoff" => File.join(generation, "handoff"), "pool" => pool, "local_snapshot" => true,
          "snapshot" => receipt, "generation" => File.basename(generation)
        }
        if previous
          state["previous_source"] = %w[source generation snapshot local_snapshot signing_digest].to_h { |key| [ key, previous[key] ] }
        else
          state["bootstrap_originals"] = original
        end
        save(state, state.fetch("phase"))
      rescue StandardError
        discard(destination) if File.directory?(destination)
        raise
      end
    end

    def recover(state, &revalidate)
      if state.fetch("phase") == "bootstrap_starting"
        workers = verify_replacement(state)
        handoff(state).verify_standby(workers)
        state["bootstrap_replacement"] = workers
        save(state, "bootstrap_draining")
      end
      if state.fetch("phase") == "bootstrap_draining"
        unless verify_replacement(state) == state.fetch("bootstrap_replacement")
          raise Error, "snapshot standby boot changed during drain"
        end
        return unless stop_originals(state, &revalidate)

        save(state, "bootstrap_activating")
      end
      raise Error, "unknown snapshot bootstrap phase" unless state.fetch("phase") == "bootstrap_activating"

      activate(state)
    end

    private

    def primary_git(*arguments)
      environment = ENV.keys.grep(/\AGIT_/).to_h { |key| [ key, nil ] }
      output, status = Open3.capture2(environment, "timeout", "--kill-after=2s", "30s", "git", "-C", @root,
        *arguments, err: File::NULL)
      raise Error, "generation operation failed: git" unless status.success?

      arguments.first == "diff" ? output : output.strip
    end

    def verify_primary(local_only)
      unless ENV.fetch("RAILS_ENV", "development") == "development" && primary_git("rev-parse", "--abbrev-ref", "HEAD") == "main"
        raise Error, "local snapshots require the development primary checkout on main"
      end
      return if local_only

      primary_git("fetch", "origin", "main")
      unless primary_git("rev-parse", "FETCH_HEAD") == primary_git("rev-parse", "HEAD")
        raise Error, "integrate upstream before an automatic snapshot update; --snapshot freezes only the local tree"
      end
    end

    def changes(original, target)
      original.values.map { |worker| worker.fetch("revision") }.uniq.flat_map do |revision|
        primary_git("diff", "--name-only", "-z", revision, target).split("\0")
      end.uniq
    end

    def verify_baseline(paths)
      if paths.any? { |path| path.start_with?(*RESTRICTED) }
        raise Error, "initial snapshot requires an already-adopted workflow, schema and dependency baseline"
      end
    end

    def require_descendant(revision, original)
      raise Error, "snapshot revision must be a full commit SHA" unless DevWorkerSnapshot::REVISION.match?(revision)

      head = primary_git("rev-parse", "HEAD")
      begin
        resolved = primary_git("rev-parse", "--verify", "#{revision}^{commit}")
      rescue Error
        raise Error, "pinned snapshot revision must identify an existing commit"
      end
      raise Error, "pinned snapshot revision must identify an existing commit" unless resolved == revision

      sources = [ head ] + original.values.map { |worker| worker.fetch("revision") }
      sources.uniq.each do |source|
        primary_git("merge-base", "--is-ancestor", source, revision)
      rescue Error
        raise Error, "pinned snapshot revision must descend from every active local worker revision and the primary HEAD"
      end
      head
    end

    def discard(destination)
      @source.discard(destination)
      Dir.rmdir(File.dirname(destination))
    end

    def save(state, phase)
      state["phase"] = phase
      WorkerAdmission.write_json(@journal, state)
      state
    end

    def handoff(state)
      Handoff.new(File.join(state.fetch("new_readiness"), "handoff"), Handoff.readiness_paths(state.fetch("old_readiness")),
        Handoff.readiness_paths(state.fetch("new_readiness")), compatible_workflows: true)
    end

    def verify_replacement(state)
      workers = snapshot(Handoff.readiness_paths(state.fetch("new_readiness")))
      original = state.fetch("bootstrap_originals")
      check_services(original, workers)
      check_cohort(original.values + workers.values)
      workers.each do |role, worker|
        old = original.fetch(role)
        unless worker.fetch("workspace") == state.fetch("source") && worker.fetch("revision") == state.fetch("target") &&
            worker.fetch("slot_pool") == old.fetch("slot_pool") &&
            worker.fetch("profiles") == old.fetch("profiles")
          raise Error, "snapshot source or shared capacity changed"
        end
        check_source(worker, monotonic + 5)
      end
      workers
    end

    def stop_originals(state)
      original = state.fetch("bootstrap_originals")
      requested = state.fetch("bootstrap_stop_requested", [])
      if requested.any?
        tokens = original.values.map { |worker| stop_token(worker) }
        unless requested.sort == tokens.sort
          raise Error, "bootstrap stop is uncertain; inspect original process and signal intent"
        end
        return original.values.none? { |worker| original_present?(worker) }
      end

      directory = state.fetch("old_readiness")
      paths = Handoff.readiness_paths(directory)
      raise Error, "original bootstrap cohort changed" unless snapshot(paths) == original

      processes = original.transform_values do |worker|
        { "pid" => worker.fetch("pid"), "start_ticks" => worker.fetch("process_start_ticks") }
      end
      gates = paths.values + [ File.join(directory, "paid-worker-ready-temporal_worker"),
                               File.join(directory, "paid-worker-ready-temporal_worker-both") ]
      drain = WorkerAdmission::Drain.new(admission_root(state), paths, state.fetch("target"), processes, gate_paths: gates)
      drain.acquire(@timeout)
      begin
        check_cohort(original.values + state.fetch("bootstrap_replacement").values)
        if state["coordinated_maintenance"]
          yield
          raise Error, "standby changed during maintenance" unless verify_replacement(state) == state.fetch("bootstrap_replacement")
          handoff(state).verify_standby(state.fetch("bootstrap_replacement"))
        end
      rescue StandardError
        drain.abort
        raise
      end
      drain.checkpoint("stopping")
      state["bootstrap_admission_generation"] = drain.generation
      state["bootstrap_stop_requested"] = []
      original.each_value do |worker|
        state.fetch("bootstrap_stop_requested") << stop_token(worker)
        save(state, "bootstrap_draining")
        stop_process(worker)
      end
      deadline = monotonic + @timeout
      while original.values.any? { |worker| original_present?(worker) }
        return false if monotonic >= deadline

        sleep 0.05
      end
      drain.checkpoint("stopped")
      true
    ensure
      drain&.close
    end

    def stop_token(worker)
      "#{worker.fetch("pid")}:#{worker.fetch("process_start_ticks")}"
    end

    def admission_root(state)
      return @root unless state["coordinated_maintenance"]

      sources = state.fetch("bootstrap_originals").values.map { |worker| worker.fetch("workspace") }.uniq
      raise Error, "maintenance requires one immutable original source" unless sources.one? && sources.first != @root

      sources.first
    end

    def activate(state)
      original = state.fetch("bootstrap_originals")
      raise Error, "snapshot original process remains alive" if original.values.any? { |worker| original_present?(worker) }

      ack = metadata(File.join(admission_root(state), "tmp/worker-admission.json"))
      unless ack["phase"] == "acknowledged" && %w[stopping stopped].include?(ack["update_phase"]) &&
          ack["generation"] == state.fetch("bootstrap_admission_generation") && ack["target_revision"] == state.fetch("target") &&
          ack["workspace"] == admission_root(state) && ack["snapshots"] == original
        raise Error, "snapshot original acknowledgement is not verified"
      end
      replacement = verify_replacement(state)
      unless replacement == state.fetch("bootstrap_replacement")
        raise Error, "snapshot replacement boot changed before activation"
      end
      handoff(state).release_standby(state.fetch("pool"), replacement, state.fetch("generation"))
      save(state, state["coordinated_maintenance"] ? "adopted" : "active")
    end
  end
end
