# frozen_string_literal: true

require "shellwords"
require_relative "dev_worker_signing"
require_relative "rolling_worker_handoff"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008 DEVELOPMENT-ENVIRONMENT-UPDATE-011 DEVELOPMENT-ENVIRONMENT-UPDATE-014
  class DevWorkerLaunch
    include WorkerAdmission::RollingWorkerIdentity

    Error = WorkerAdmission::AdmissionError
    CONFIGURATION = %w[.env .env.development .env.local .env.development.local config/master.key
                       config/credentials/development.key .bundle/config].freeze
    DATABASES = %w[PAID_DEVELOPMENT_DATABASE PAID_DEVELOPMENT_CABLE_DATABASE].freeze
    SUPERVISOR_ARGUMENTS = %w[--daemonize --any-can-die --no-port --timeout 45].freeze

    def initialize(root, state, timeout:)
      @root = File.realpath(root)
      @state = state
      @source = state.fetch("source")
      @generation = state.fetch("new_readiness")
      @markers = WorkerAdmission::RollingWorkerHandoff.readiness_paths(@generation)
      @procfile = File.join(@generation, "Procfile")
      @socket = File.join(@generation, "overmind.sock")
      @timeout = timeout
      @supervisor = DevWorkerSupervisor.new(@root)
      @signing = DevWorkerSigning.new(@root, @supervisor)
    end

    def start
      if supervisor_running?
        @signing.verify_recovery(@source, ENV.to_h, @state.fetch("signing_digest"))
        return wait_for_workers
      end
      if @state["launch_requested"]
        raise Error, "replacement launch is uncertain; inspect its supervisor before retry"
      end
      if @markers.values.any? { |path| File.exist?(path) }
        raise Error, "replacement supervisor unavailable; inspect existing generation before retry"
      end

      prepare_checkout
      settings = launch_settings
      environment = ENV.to_h.merge(settings).merge("OVERMIND_AUTO_RESTART" => "")
      command("bundle", "check", cwd: @source, environment:, timeout: 60)
      digest = @signing.prepare(@source, environment)
      has_previous_source = @state.key?("previous_source")
      previous_source = @state["previous_source"]
      previous_digest = previous_source.is_a?(Hash) && previous_source["signing_digest"]
      if has_previous_source && !previous_digest.to_s.match?(/\A[0-9a-f]{64}\z/)
        raise Error, "recorded previous development signing configuration is unavailable"
      end
      expected = has_previous_source ? previous_digest : @state.fetch("signing_digest", digest)
      if expected != digest
        raise Error, "recorded development signing configuration changed; preserve existing workers"
      end
      @state["signing_digest"] = digest
      write_procfile(settings)
      @signing.verify(@source, environment, digest)
      if (version = @state["comment_migration"])
        raise Error, "invalid comment migration version" unless version.is_a?(String) && version.match?(/\A\d{14}\z/)
        clean = command("git", "status", "--porcelain", "--untracked-files=normal", cwd: @source)
        raise Error, "comment migration requires a clean target checkout" unless clean.empty?

        command("bin/rails", "db:migrate:up:primary", "VERSION=#{version}", cwd: @source,
          environment: environment.merge("PAID_SKIP_AUTO_SCHEMA_DUMP" => "1", "RAILS_ENV" => "development"), timeout: 60)
      end
      @state["launch_requested"] = true
      WorkerAdmission.write_json(File.join(@root, "tmp/dev-worker-generations/current.json"), @state)
      launch_supervisor(@source, @procfile, @socket, environment)
      wait_for_workers
    end

    def cold_launch(previous)
      # Reuse the recorded operating configuration and preserve old readiness
      # until the replacement workers publish their own boot identities.
      primary_socket = File.join(@root, ".overmind.sock")
      environment = ENV.to_h.merge(recorded_databases)
      environment["PAID_DEV_UPDATE_WORKSPACE"] = @root
      environment["PAID_DEV_UPDATE_OVERMIND_SOCKET"] = primary_socket
      command("bundle", "check", cwd: @source, environment:, timeout: 60)
      @signing.verify_startup(@source, environment, @state["signing_digest"])
      %w[build build:css].each { |task| command("yarn", task, cwd: @root, environment:, timeout: 120) }
      primary = File.join(@generation, "Procfile.primary")
      lines = File.readlines(File.join(@root, "Procfile.dev")).reject { |line| line.start_with?("worker_poll:", "worker_agent:") }
      # Replace the generated file atomically, including a stale symlink.
      temporary = "#{primary}.#{SecureRandom.hex(16)}"
      File.open(temporary, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) { |file| file.write(lines.join) }
      File.rename(temporary, primary)
      @signing.verify_startup(@source, environment, @state["signing_digest"])
      [ [ @source, @procfile, @socket ], [ @root, primary, primary_socket ] ].each do |cwd, file, socket|
        File.unlink(socket) if File.exist?(socket)
        launch_supervisor(cwd, file, socket, environment)
      end
      wait_for_workers(previous)
    ensure
      File.unlink(temporary) if temporary && File.exist?(temporary)
    end

    def wait_for_workers(previous = nil)
      deadline = monotonic + @timeout
      while monotonic < deadline
        if @markers.values.all? { |path| File.exist?(path) } && fresh_boots?(previous)
          return verify_workers(previous)
        end
        sleep 0.1
      end
      raise Error, "replacement readiness timed out; inspect the recorded supervisors"
    end

    def verify_workers(previous)
      workers = snapshot(@markers)
      workers.each_value do |worker|
        unless worker.fetch("revision") == @state.fetch("target") && worker.fetch("workspace") == @source
          raise Error, "replacement booted an unexpected source or revision"
        end
        check_source(worker, monotonic + 5)
      end
      check_services(previous, workers) if previous
      workers
    end

    private

    def fresh_boots?(previous)
      return true unless previous

      @markers.all? do |role, path|
        metadata(path).dig("admission", "boot_id") != previous.fetch(role).fetch("boot_id")
      end
    end

    def prepare_checkout
      target = @state.fetch("target")
      raise Error, "replacement checkout revision is invalid" unless target.match?(/\A[0-9a-f]{40}\z/)

      command("git", "worktree", "add", "--detach", @source, target) unless File.exist?(@source)
      raise Error, "replacement checkout revision changed" unless command("git", "rev-parse", "HEAD", cwd: @source) == target

      CONFIGURATION.each do |relative|
        original = File.join(@root, relative)
        destination = File.join(@source, relative)
        next unless File.file?(original) && !File.exist?(destination)

        FileUtils.mkdir_p(File.dirname(destination))
        File.symlink(original, destination)
      end
    end

    def database_names
      output = command("bundle", "exec", "ruby", "-rdotenv", "-rjson", "-r./config/worktree_database_names", "-e", <<~RUBY)
        Dotenv.load(".env.development.local", ".env.local", ".env.development", ".env")
        print JSON.generate([Paid::WorktreeDatabaseNames.development_primary_name,
                             Paid::WorktreeDatabaseNames.development_cable_name])
      RUBY
      JSON.parse(output)
    end

    def launch_settings
      primary, cable = database_names
      {
        "PAID_DEVELOPMENT_DATABASE" => primary, "PAID_DEVELOPMENT_CABLE_DATABASE" => cable,
        "PAID_WORKER_SLOT_POOL_DIRECTORY" => @state.fetch("pool"), "PAID_WORKER_STANDBY" => "1",
        "TEMPORAL_PROMETHEUS_BIND_ADDRESS" => "127.0.0.1:0",
        "PAID_DEV_UPDATE_OVERMIND_SOCKET" => @supervisor.primary_socket
      }
    end

    def write_procfile(settings)
      lines = @markers.map do |role, marker|
        assignments = settings.merge("TEMPORAL_WORKER_MODE" => role, "WORKER_READINESS_FILE" => marker,
          "PAID_DEV_UPDATE_WORKSPACE" => @root)
        prefix = assignments.map { |name, value| "#{name}=#{Shellwords.escape(value)}" }.join(" ")
        "worker_#{role}: #{prefix} bin/dev-temporal-worker --mode=#{role}\n"
      end
      raise Error, "unsafe worker Procfile" if File.symlink?(@procfile)
      if File.exist?(@procfile)
        raise Error, "recorded worker Procfile has changed" unless File.binread(@procfile) == lines.join
        return
      end
      File.open(@procfile, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) { |file| file.write(lines.join) }
    end

    def recorded_databases
      line = File.open(@procfile, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        raise Error, "unsafe worker Procfile" unless file.stat.file? && file.size <= 65_536

        file.readline
      end
      tokens = Shellwords.split(line.split(": ", 2).last)
      assignments = tokens.take_while { |token| token.include?("=") }.to_h { |token| token.split("=", 2) }
      assignments.slice(*DATABASES).tap do |names|
        raise Error, "recorded operating databases are unavailable" unless names.size == DATABASES.size
      end
    end

    def supervisor_running?
      return false unless File.directory?(@source)

      result = system("timeout", "5s", "overmind", "status", "--socket", @socket, chdir: @source,
        out: File::NULL, err: File::NULL)
      raise Error, "replacement supervisor observation failed" if result.nil? || $?.exitstatus.to_i >= 124 || $?.signaled?

      result
    end

    def launch_supervisor(cwd, procfile, socket, environment)
      command("overmind", "start", *SUPERVISOR_ARGUMENTS, "--root", cwd, "--procfile", procfile, "--socket", socket,
        cwd:, environment:)
    end

    def command(*arguments, cwd: @root, environment: ENV.to_h, timeout: 30)
      output, status = Open3.capture2(environment, "timeout", "--kill-after=2s", "#{timeout}s", *arguments,
        chdir: cwd, unsetenv_others: true, err: File::NULL)
      raise Error, "generation operation failed: #{arguments.first}" unless status.success?

      output.strip
    end
  end
end
