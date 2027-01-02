# frozen_string_literal: true

require "optparse"
require_relative "dev_local_updates"
require_relative "dev_worker_capacity"
require_relative "dev_worker_comment_migration"
require_relative "dev_worker_generation_snapshot"
require_relative "dev_worker_launch"
require_relative "dev_worker_adoption"
require_relative "dev_worker_maintenance"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008 DEVELOPMENT-ENVIRONMENT-UPDATE-024
  class DevWorkerGenerations
    include WorkerAdmission::RollingWorkerIdentity

    Error = WorkerAdmission::AdmissionError
    Handoff = WorkerAdmission::RollingWorkerHandoff
    DEPENDENCY_FILES = %w[Gemfile Gemfile.lock package.json yarn.lock].freeze
    MODES = %w[auto snapshot recover drained rollback verify-stopped finish-drained startup].freeze
    STATUS = { 0 => "complete", 2 => "pending", 3 => "unmanaged", 4 => "stopped" }.freeze
    ENVIRONMENT_OVERRIDES = %w[BUNDLE_BIN_PATH BUNDLE_GEMFILE BUNDLER_SETUP BUNDLER_VERSION RUBYLIB
                               RUBYOPT RUBYGEMS_GEMDEPS PORT TMUX].freeze

    def initialize(root, readiness: ENV.fetch("TMPDIR", "/tmp"), timeout: 120)
      raise Error, "invalid generation observation budget" unless timeout.positive? && timeout <= 120

      @root = File.realpath(root)
      @directory = File.join(@root, "tmp/dev-worker-generations")
      @journal = File.join(@directory, "current.json")
      @readiness = File.expand_path(readiness)
      @timeout = timeout
      @supervisor = DevWorkerSupervisor.new(@root)
      @adoption = DevWorkerAdoption.new(@root, @readiness, timeout:)
      @maintenance = DevWorkerMaintenance.new(@root, @readiness, timeout:)
      @snapshotter = DevWorkerGenerationSnapshot.new(@root, @readiness, timeout:)
    end

    def run(mode = "auto", revision: nil)
      raise Error, "unknown generation operation" unless MODES.include?(mode)
      raise Error, "a pinned source revision requires explicit snapshot mode" if revision && mode != "snapshot"

      self.class.private_directory(@directory)
      WorkerAdmission.with_controller_lock(File.join(@directory, "update.lock")) do
        transition = File.join(@directory, "executor-transition.json")
        if File.exist?(transition) || File.symlink?(transition)
          raise Error, "an executor transition owns this workspace; use its recorded operating target"
        end
        if File.exist?(@journal) || File.symlink?(@journal)
          managed(metadata(@journal), mode, revision)
        else
          unmanaged(mode, revision)
        end
      end
    end

    def self.private_directory(path)
      FileUtils.mkdir_p(path, mode: 0o700)
      info = File.lstat(path)
      unless info.directory? && info.uid == Process.uid && (info.mode & 0o077).zero?
        raise Error, "generation directory must be private and owned by this user"
      end
    end

    private

    def managed(state, mode, revision)
      phase = state.fetch("phase")
      if mode == "startup"
        raise Error, "container startup requires an active generation; recover the recorded handoff explicitly" unless phase == "active"

        return startup(state)
      end
      if phase.start_with?("bootstrap_")
        raise Error, "a pinned source revision requires an active immutable local generation" if revision
        unless %w[auto snapshot recover].include?(mode) || (mode == "drained" && state["coordinated_maintenance"])
          raise Error, "initial snapshot conversion must finish its recorded drain and activation"
        end
        return resume_snapshot(state)
      end
      if state["schema_update"] || state["schema_stop"]
        raise Error, "finish the recorded migration before requesting another operation" if revision || !%w[auto recover snapshot drained].include?(mode)

        return state["schema_update"] ? resume_schema(state) : restart_schema(state)
      end
      raise Error, "unknown generation phase" unless %w[starting handoff adopted active maintenance stopped].include?(phase)
      if mode == "drained" && state["local_snapshot"]
        raise Error, "finish the pending handoff before maintenance" unless phase == "active"
        raise Error, "finish GoodJob adoption before maintenance" unless state.dig("good_job_adoption", "status") == "adopted" &&
          state.dig("good_job_adoption", "target") == state["target"]
        return prepare(state, drained: true)
      end
      return @maintenance.finish_drained(state) if mode == "finish-drained"
      if mode == "verify-stopped"
        @maintenance.verify_stopped(state)
        return 0
      end
      if %w[maintenance stopped].include?(phase) || mode == "drained"
        raise Error, "a pinned source revision requires an active immutable local generation; the drained maintenance must finish first" if revision

        return @maintenance.drain(state)
      end
      if mode == "rollback"
        raise Error, "rollback requires an unfinished handoff before retirement" unless phase == "handoff"

        return handoff(state, rollback: true) == "rolled_back" ? restore_previous(state) : 2
      end
      return resume(state) unless phase == "active"

      active(state, mode, revision)
    end

    def active(state, mode, revision)
      jobs = state.fetch("good_job_adoption", {})
      raise Error, "malformed GoodJob adoption metadata" unless jobs.is_a?(Hash)

      pending = jobs["status"] != "adopted" || jobs["target"] != state.fetch("target")
      if mode == "recover" || (%w[auto snapshot].include?(mode) && pending)
        if revision && revision != state.fetch("target")
          raise Error, "finish existing GoodJob adoption before requesting another pinned target"
        end
        verify_sources(snapshot(Handoff.readiness_paths(state.fetch("new_readiness"))))
        return adopt_jobs(state)
      end
      if mode == "snapshot"
        if !revision && state["local_snapshot"] && ENV["DEV_UPDATE_TRIGGER_SOURCE"] == "local_source_watcher" &&
            DevLocalUpdates.enabled?(@root) && primary_clean?
          head = primary_git("rev-parse", "HEAD")
          upstream = primary_git("for-each-ref", "--format=%(objectname)", "refs/remotes/origin/main")
          return prepare(state, integrated: head) if head == upstream
        end
        return prepare_snapshot(state, local_only: true, revision:)
      end
      if DevLocalUpdates.enabled?(@root) && !primary_clean?
        return prepare_snapshot(state, local_only: false, revision: nil)
      end

      prepare(state)
    end

    def unmanaged(mode, revision)
      unless %w[auto snapshot drained].include?(mode)
        raise Error, "no managed generation owns this operation"
      end
      return prepare_snapshot(nil, local_only: true, revision:) if mode == "snapshot"
      return 3 if mode == "drained"
      return prepare_snapshot(nil, local_only: false, revision: nil) if DevLocalUpdates.enabled?(@root)

      paths = Handoff.readiness_paths(@readiness)
      return 3 unless paths.values.all? { |path| File.exist?(path) }
      paths.each_value do |path|
        admission = WorkerAdmission.read_json(path)["admission"]
        return 3 unless admission.is_a?(Hash) && admission["slot_pool"].is_a?(Hash) && admission["slot_pool"]["protocol"].eql?(2)
      end
      raise Error, "dirty primary source requires bin/dev-update --snapshot" unless primary_clean?

      prepare(nil)
    end

    def prepare_snapshot(previous, local_only:, revision:)
      state = @snapshotter.prepare(previous, local_only:, revision:) do |old|
        unless previous || @supervisor.primary_can_retire? || @supervisor.orphan_can_retire?(old)
          raise Error, "primary supervisor does not support worker-only retirement"
        end
        check_capacity(old)
      end
      return 0 unless state

      previous ? resume(state) : resume_snapshot(state)
    end

    def resume_snapshot(state)
      launcher(state).start if state.fetch("phase") == "bootstrap_starting"
      active = @snapshotter.recover(state) { verify_maintenance_target(state.fetch("target")) }
      return resume(active) if active && active["phase"] == "adopted"

      active ? adopt_jobs(active) : 2
    end

    def prepare(previous, drained: false, integrated: nil)
      raise Error, "rolling dev updates require the development environment" unless development?
      raise Error, "rolling updates require the primary checkout on main" unless primary_git("rev-parse", "--abbrev-ref", "HEAD") == "main"
      raise Error, "managed updates require a clean primary checkout; local edits are preserved" unless primary_clean?

      old_directory = previous ? previous.fetch("new_readiness") : @readiness
      old = snapshot(Handoff.readiness_paths(old_directory))
      check_cohort(old.values)
      begin
        verify_sources(old)
      rescue Error
        return 3 unless previous

        raise
      end
      return 3 unless previous || @supervisor.primary_can_retire?

      unless integrated
        primary_git("fetch", "origin", "main")
      end
      target = integrated || primary_git("rev-parse", "FETCH_HEAD")
      current = primary_git("rev-parse", "HEAD")
      primary_git("merge-base", "--is-ancestor", current, target)
      raise Error, "primary moved during watcher preflight" if integrated && current != target

      revisions = ([ current ] + old.values.map { |worker| worker.fetch("revision") }).uniq
      changes = revisions.flat_map do |revision|
        primary_git("diff", "--name-only", "-z", revision, target).split("\0")
      end
      incompatible = changes.uniq.reject { |path| DevWorkerGenerationSnapshot.compatible?([ path ]) }
      leaving_snapshot = previous && previous["local_snapshot"]
      if previous && revisions == [ current ] && migration_update?(current, target, incompatible)
        unless drained
          comment_migration = DevWorkerCommentMigration.new(method(:primary_git)).version(current, target, incompatible)
        end
        schema_update = !comment_migration
        incompatible.clear
      end
      raise Error, "integrate upstream main before drained maintenance" if drained && current != target && !schema_update

      drained ||= leaving_snapshot && current == target && incompatible.any? && (incompatible - DEPENDENCY_FILES).empty?
      incompatible -= DEPENDENCY_FILES if drained
      if incompatible.any?
        return 3 unless previous

        if previous["local_snapshot"]
          paths = incompatible.first(5).map(&:inspect).join(", ")
          raise Error, "local snapshot requires coordinated maintenance for #{paths}; current workers are preserved"
        end
        raise Error, "cumulative changes require bin/dev-update --drained"
      end
      if changes.empty? && !leaving_snapshot
        return 3 unless previous

        command("bin/rails", "prompts:sync_defaults", timeout: 60)
        return 0
      end
      if schema_update
        verify_schema_preflight(previous, old, current)
      elsif drained
        unless old.values.all? { |worker| worker["workspace"] == previous["source"] && worker["revision"] == previous["target"] }
          raise Error, "worker identity differs from the active snapshot"
        end
        verify_maintenance_target(target)
      elsif leaving_snapshot || comment_migration
        verify_primary_web
      end
      check_capacity(old)
      pool = old.fetch("agent").fetch("slot_pool").fetch("directory")
      unless old.values.all? { |worker| worker.fetch("slot_pool").fetch("directory") == pool }
        raise Error, "old worker roles do not share one slot pool"
      end
      directory = File.join(@directory, SecureRandom.hex(16))
      self.class.private_directory(directory)
      state = { "phase" => "starting", "target" => target, "old_revision" => old.fetch("agent").fetch("revision"),
                "old_readiness" => old_directory, "new_readiness" => directory, "source" => File.join(directory, "source"),
                "handoff" => File.join(directory, "handoff"), "pool" => pool, "generation" => File.basename(directory) }
      if previous
        state["previous_source"] = previous.slice("source", "generation", "signing_digest", "local_snapshot", "snapshot")
      end
      state["comment_migration"] = comment_migration if comment_migration
      return resume_schema(previous.merge("schema_update" => state)) if schema_update

      if drained
        state.merge!("phase" => "bootstrap_starting", "coordinated_maintenance" => true, "bootstrap_originals" => old)
      end
      save(state, state.fetch("phase"))
      drained ? resume_snapshot(state) : resume(state)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-007 DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def migration_update?(current, target, paths)
      migrations = paths - [ "db/schema.rb" ]
      return false unless migrations.any? && migrations.all? { |path| DevWorkerCommentMigration::PATH.match?(path) }

      entries = primary_git("diff", "--name-status", "--no-renames", "-z", current, target, "--", "db").split("\0")
      expected = migrations.flat_map { |path| [ "A", path ] }
      expected += [ "M", "db/schema.rb" ] if paths.include?("db/schema.rb")
      entries == expected
    end

    def verify_schema_preflight(previous, workers, current)
      unless previous["target"] == current && previous.dig("good_job_adoption", "status") == "adopted" &&
          previous.dig("good_job_adoption", "target") == current &&
          workers.values.all? { |worker| worker["workspace"] == previous["source"] }
        raise Error, "migration requires the active managed source and completed GoodJob adoption"
      end
      verify_schema_services(previous)
      command("env", "BUNDLE_FROZEN=true", "bundle", "check", timeout: 60)
    end

    def verify_schema_services(previous)
      status = supervisor_status(@supervisor.primary_socket, @root)
      unless status && @supervisor.web_running?(status) && @supervisor.jobs_running?(status) &&
          @adoption.observe(previous).first == "adopted"
        raise Error, "migration requires controllable web and GoodJob services on the recorded source"
      end
    end

    def verify_schema_checkout(plan, before_stop: false)
      allowed = [ plan.fetch("old_revision") ]
      allowed << plan.fetch("target") unless before_stop
      unless development? && primary_git("rev-parse", "--abbrev-ref", "HEAD") == "main" &&
          allowed.include?(primary_git("rev-parse", "HEAD")) && primary_clean?
        raise Error, "migration requires the recorded clean main checkout"
      end
    end

    def resume_schema(state)
      plan = state.fetch("schema_update")
      unless %w[active maintenance stopped].include?(state["phase"]) && state["target"] == plan["old_revision"] &&
          state["new_readiness"] == plan["old_readiness"] && plan["target"].match?(/\A[0-9a-f]{40}\z/)
        raise Error, "invalid managed migration plan"
      end
      verify_schema_checkout(plan, before_stop: state["phase"] != "stopped")
      result = @maintenance.drain(state) do
        verify_schema_checkout(plan, before_stop: true)
        verify_schema_services(state)
      end
      return 2 unless result == 4

      stop_control_plane(state.fetch("source"))
      verify_schema_checkout(plan)
      primary_git("merge", "--ff-only", "--no-overwrite-ignore", plan.fetch("target"))
      command("env", "PAID_SKIP_AUTO_SCHEMA_DUMP=1", "bin/rails", "db:migrate", timeout: 120)
      plan["schema_stop"] = state.except("schema_update")
      save(plan, "starting")
      restart_schema(plan)
    end

    def stop_control_plane(source)
      socket = @supervisor.primary_socket
      deadline = monotonic + @timeout
      requested = false
      loop do
        status = supervisor_status(socket, @root)
        raise Error, "primary supervisor unavailable during migration" unless status
        return if @supervisor.control_plane_stopped?(status, source)
        raise Error, "web and GoodJob did not stop for migration" if monotonic >= deadline

        unless requested
          command("overmind", "stop", "--socket", socket, "web", "jobs")
          requested = true
        end
        sleep 0.2
      end
    end

    def restart_schema(state)
      raise Error, "invalid migration restart phase" unless %w[starting adopted].include?(state["phase"])

      previous = state.fetch("schema_stop")
      @maintenance.verify_stopped(previous)
      verify_schema_checkout(state)
      raise Error, "migrated checkout moved" unless primary_git("rev-parse", "HEAD") == state["target"]

      if state["phase"] == "starting"
        workers = launcher(state).start
        check_services(previous.fetch("maintenance_snapshots"), workers)
        controller(state).verify_standby(workers)
        save(state, "adopted")
      end
      workers = snapshot(Handoff.readiness_paths(state.fetch("new_readiness")))
      controller(state).verify_standby(workers)
      socket = @supervisor.primary_socket
      status = supervisor_status(socket, @root)
      raise Error, "primary supervisor unavailable after migration" unless status
      command("overmind", "restart", "--socket", socket, "jobs") unless @supervisor.jobs_running?(status)
      return 2 unless @adoption.adopt(state)

      @adoption.update_primary(state)
      verify_startup_web(socket)
      raise Error, "replacement workers changed during service startup" unless snapshot(Handoff.readiness_paths(state.fetch("new_readiness"))) == workers

      controller(state).release_standby(state.fetch("pool"), workers, state.fetch("generation"))
      state.delete("schema_stop")
      save(state, "active")
      0
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def verify_maintenance_target(target)
      unless development? && primary_git("rev-parse", "--abbrev-ref", "HEAD") == "main" &&
          primary_git("rev-parse", "HEAD") == target && primary_clean?
        raise Error, "maintenance requires the integrated clean main revision"
      end
      command("env", "BUNDLE_FROZEN=true", "bundle", "check", timeout: 60)
      command("yarn", "check", "--integrity", "--ignore-scripts", timeout: 60)
      verify_primary_web
    end

    def verify_primary_web
      status = supervisor_status(@supervisor.primary_socket, @root)
      raise Error, "primary web supervisor is unavailable; preserve the active snapshot" unless status && @supervisor.web_running?(status)
    end

    def check_capacity(old)
      DevWorkerCapacity.check_memory
      DevWorkerCapacity.check_database_headroom(@root, old)
    end

    def primary_clean?
      primary_git("status", "--porcelain", "--untracked-files=normal").empty?
    end

    def primary_git(*arguments)
      command("git", *arguments)
    end

    def development?
      ENV.fetch("RAILS_ENV", "development") == "development"
    end

    def command(*arguments, cwd: @root, timeout: 30)
      output, status = Open3.capture2("timeout", "--kill-after=2s", "#{timeout}s", *arguments, chdir: cwd, err: File::NULL)
      raise Error, "generation operation failed: #{arguments.first}" unless status.success?

      arguments[1] == "diff" ? output : output.strip
    end

    def verify_sources(workers)
      workers.each_value { |worker| check_source(worker, monotonic + 5) }
    end

    def launcher(state)
      DevWorkerLaunch.new(@root, state, timeout: @timeout)
    end

    def controller(state)
      Handoff.new(state.fetch("handoff"), Handoff.readiness_paths(state.fetch("old_readiness")),
        Handoff.readiness_paths(state.fetch("new_readiness")), compatible_workflows: true)
    end

    def handoff(state, rollback: false)
      controller(state).run(@timeout, rollback:)
    end

    def save(state, phase)
      state["phase"] = phase
      WorkerAdmission.write_json(@journal, state)
    end

    def adopt_jobs(state)
      @adoption.adopt(state) ? 0 : 2
    end

    def resume(state)
      if state["phase"] == "starting"
        launcher(state).start
        save(state, "handoff")
      end
      if state["phase"] == "handoff"
        result = handoff(state)
        return restore_previous(state) if result == "rolled_back"
        return 2 unless result == "complete"

        save(state, "adopted")
      end
      if state["local_snapshot"]
        save(state, "active")
        return adopt_jobs(state)
      end
      return 2 unless @adoption.adopt(state)

      @adoption.update_primary(state)
      save(state, "active")
      0
    end

    def restore_previous(state)
      state["new_readiness"] = state.fetch("old_readiness")
      state["target"] = state.fetch("old_revision")
      state.delete("generation")
      state.delete("signing_digest")
      state.merge!(state.fetch("previous_source", {}))
      save(state, "active")
      adopt_jobs(state)
    end

    def startup(state)
      raise Error, "managed startup requires the development environment" unless development?

      directory = state.fetch("new_readiness")
      source = state.fetch("source")
      markers = Handoff.readiness_paths(directory)
      previous = markers.transform_values { |path| metadata(path).fetch("admission") }
      previous.each_value do |worker|
        unless worker.fetch("workspace") == source && worker.fetch("revision") == state.fetch("target")
          raise Error, "startup readiness disagrees with the recorded source"
        end
        unless positive_integer?(worker["pid"]) && WorkerAdmission::Drain::UUID.match?(worker["boot_id"].to_s)
          raise Error, "recorded worker process identity is malformed"
        end
      end
      verify_sources(previous)
      check_services(previous, previous)
      sockets = [ File.join(directory, "overmind.sock"), File.join(@root, ".overmind.sock") ]
      statuses = sockets.map { |path| supervisor_status(path, source) }
      cold = statuses.none?
      if cold
        @supervisor.verify_cold_start(markers, previous, source)
        workers = launcher(state).cold_launch(previous)
        verify_startup_supervisors(sockets, source)
        controller(state).verify_standby(workers)
      else
        raise Error, "partial startup requires explicit recovery; preserve live supervisors" unless statuses.all?

        sockets.zip(statuses).each { |path, status| @supervisor.verify_status(path, status) }
        workers = launcher(state).verify_workers(previous)
      end
      if cold || markers.values.any? { |path| File.exist?(WorkerAdmission.request_path(path)) }
        controller(state).release_standby(state.fetch("pool"), workers, state.fetch("generation"))
      end
      result = adopt_jobs(state)
      verify_startup_supervisors(sockets, source) if cold
      verify_startup_web(sockets.last)
      result
    end

    def supervisor_status(path, source)
      output, status = Open3.capture2("timeout", "--kill-after=1s", "5s", "overmind", "status", "--socket", path,
        chdir: source, err: File::NULL)
      raise Error, "startup supervisor observation failed" if status.signaled? || status.exitstatus >= 124

      output if status.success?
    end

    def verify_startup_supervisors(sockets, source)
      sockets.each do |path|
        status = supervisor_status(path, source)
        raise Error, "startup supervisor unavailable" unless status

        @supervisor.verify_status(path, status)
      end
    end

    def verify_startup_web(socket)
      deadline = monotonic + @timeout
      loop do
        begin
          status = supervisor_status(socket, @root)
          raise Error, "startup web supervisor unavailable" unless status

          return @supervisor.verify_web_service(status, @root)
        rescue Error, SystemCallError, IOError, Net::HTTPError, Net::HTTPBadResponse, Timeout::Error
          raise if monotonic >= deadline

          sleep 0.2
        end
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    options = { mode: "auto", timeout: 120 }
    parser = OptionParser.new do |cli|
      cli.on("--workspace PATH") { |path| options[:root] = path }
      cli.on("--mode MODE", Paid::DevWorkerGenerations::MODES) { |mode| options[:mode] = mode }
      cli.on("--revision SHA") { |revision| options[:revision] = revision }
      cli.on("--timeout SECONDS", Float) { |timeout| options[:timeout] = timeout }
    end
    parser.parse!
    raise OptionParser::MissingArgument, "workspace" unless options[:root] && ARGV.empty?

    (ENV.keys.grep(/\AGIT_/) + Paid::DevWorkerGenerations::ENVIRONMENT_OVERRIDES).each { |name| ENV.delete(name) }
    manager = Paid::DevWorkerGenerations.new(options.fetch(:root), timeout: options.fetch(:timeout))
    result = manager.run(options.fetch(:mode), revision: options[:revision])
    puts JSON.generate(status: Paid::DevWorkerGenerations::STATUS.fetch(result))
    exit result
  rescue OptionParser::ParseError
    warn parser
    exit 2
  rescue StandardError => error
    known = [ Paid::WorkerAdmission::AdmissionError, Paid::DevWorkerSnapshot::Error, Paid::DevLocalUpdates::Error ]
    reason = known.include?(error.class) ? error.message : error.class.name
    warn JSON.generate(status: "deferred", reason:)
    exit 1
  end
end
