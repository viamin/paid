# frozen_string_literal: true

require "digest"
require "etc"
require "net/http"
require "open3"
require "socket"
require_relative "worker_admission_cohort"
require_relative "rolling_worker_identity"
require_relative "rolling_worker_handoff"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008 DEVELOPMENT-ENVIRONMENT-UPDATE-011 DEVELOPMENT-ENVIRONMENT-UPDATE-014
  class DevWorkerSupervisor < WorkerAdmission::Cohort
    include WorkerAdmission::RollingWorkerIdentity

    Error = WorkerAdmission::AdmissionError
    SIGNING_VARIABLES = %w[SECRET_KEY_BASE SECRET_KEY_BASE_DUMMY RAILS_MASTER_KEY].freeze
    SERVICES = %w[overmind tmux bin/jobs bin/temporal_worker bin/dev- puma bin/rails].freeze
    WORKERS = %w[worker_poll worker_agent].freeze
    # sizeof(sockaddr_un.sun_path) - 1 on Linux; Socket.sockaddr_un raises ArgumentError past this.
    MAX_SOCKET_PATH_BYTES = 108
    ASSET_PROBE = <<~RUBY
      assets = Rails.application.assets
      builds = %w[application.css application.js].to_h do |name|
        asset = assets.load_path.find(name)
        raise "unexpected asset source" unless asset.path.realpath == Rails.root.join("app/assets/builds", name).realpath
        [File.join(assets.prefix, asset.digested_path), Digest::SHA256.hexdigest(asset.compiled_content)]
      end
      puts "worker_assets:" + JSON.generate(builds)
    RUBY

    def initialize(workspace, proc_root: "/proc", environment: ENV)
      super(workspace, proc_root:)
      @environment = environment
    end

    def primary_can_retire?
      candidates = primary_supervisors
      return false unless candidates.one?

      arguments, environment = candidates.first
      allowed = []
      restart = environment.fetch("OVERMIND_AUTO_RESTART", "")
      arguments.each_cons(2) do |option, value|
        allowed.concat(value.split(",")) if %w[--can-die -c].include?(option)
        restart = value if %w[--auto-restart -r].include?(option)
      end
      restart.empty? && (arguments.include?("--any-can-die") || (WORKERS - allowed).empty?)
    end

    def signing_environment
      supervisors = primary_supervisors
      return supervisors.first.last.slice(*SIGNING_VARIABLES) if supervisors.one?
      return if supervisors.any?

      orphan_signing_environment
    end

    def primary_socket
      socket_path(@environment.fetch("PAID_DEV_UPDATE_OVERMIND_SOCKET", @environment.fetch("OVERMIND_SOCKET", ".overmind.sock")))
    end

    def primary_socket_absent?
      socket_absent?(primary_socket, 1)
    rescue SystemCallError, SocketError, Error
      false
    end

    def orphan_can_retire?(workers)
      return false unless workers.keys.sort == %w[agent poll] && primary_socket_absent?

      each_owned_process do |directory|
        next unless File.read(File.join(directory, "comm")).strip == "overmind"
        return false if File.realpath(File.join(directory, "cwd")) == @workspace
      end
      servers = workers.map do |role, worker|
        return false unless worker.fetch("workspace") == @workspace && wrapper_unchanged?(worker.fetch("revision"))

        tmux_server(worker.fetch("pid"), role)
      end
      servers.uniq.one?
    rescue SystemCallError, ArgumentError, KeyError, Error
      false
    end

    def web_running?(status)
      supervisor_rows(status).dig("web", 1) == "running"
    end

    def jobs_running?(status)
      supervisor_rows(status).dig("jobs", 1) == "running"
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-008
    def control_plane_stopped?(status, source)
      rows = supervisor_rows(status)
      return false unless %w[web jobs].all? { |role| rows.dig(role, 1) == "dead" }

      each_owned_process do |directory|
        cwd = File.realpath(File.join(directory, "cwd"))
        next unless cwd == @workspace || cwd == source

        arguments = bounded_bytes(File.join(directory, "cmdline")).split("\0")
        return false if arguments.any? { |argument| argument.end_with?("bin/jobs") || argument.start_with?("puma ") }
      end
      true
    end

    def verify_status(path, status)
      rows = supervisor_rows(status)
      rows = rows.except(*WORKERS) if path == File.join(@workspace, ".overmind.sock")
      raise Error, "startup left a dead service; inspect the recorded supervisor" if rows.values.any? { |_, state| state == "dead" }
    end

    def verify_cold_start(markers, workers, source)
      markers.each_value do |path|
        request = WorkerAdmission.request_path(path)
        if File.exist?(request) || File.symlink?(request)
          raise Error, "recorded worker admission is owned; explicit recovery required"
        end
      end
      boot = File.foreach(File.join(@proc_root, "stat")).find { |line| line.start_with?("btime ") }
      started = Integer(boot.split.fetch(1), 10) + WorkerAdmission.start_ticks(1, @proc_root).fdiv(Etc.sysconf(Etc::SC_CLK_TCK))
      if markers.values.any? { |path| File.mtime(path).to_f >= started }
        raise Error, "readiness is not from an earlier container; explicit recovery required"
      end
      if workers.values.any? { |worker| process_exists?(worker) }
        raise Error, "recorded worker still exists; explicit recovery required"
      end

      generation_root = File.join(@workspace, "tmp/dev-worker-generations")
      each_owned_process do |directory|
        args = bounded_bytes(File.join(directory, "cmdline"))
        next unless SERVICES.any? { |service| args.include?(service) }

        cwd = File.realpath(File.join(directory, "cwd"))
        if cwd == source || cwd == @workspace || cwd.start_with?("#{generation_root}/")
          raise Error, "operating source still has live services; preserve existing owners"
        end
      end
      [ File.join(File.dirname(source), "overmind.sock"), File.join(@workspace, ".overmind.sock") ].each do |path|
        raise Error, "supervisor socket is live; preserve existing owners" unless socket_absent?(path, 2)
      end
    end

    def verify_web_service(status, source)
      ancestor, state = supervisor_rows(status)["web"]
      raise Error, "startup web service is not running" unless state == "running"

      records = process_snapshot(observation_deadline)
      owners = records.keys.select do |pid|
        next false unless WorkerAdmission.descends_from?(pid, ancestor, records)
        next false unless File.realpath(File.join(@proc_root, pid.to_s, "cwd")) == source

        verify_web_health(pid, source)
        true
      rescue Errno::ENOENT, Errno::ESRCH, Error
        false
      end
      raise Error, "startup web process ownership is unknown" unless owners.one?
    end

    def verify_web_health(pid, source)
      verify_listeners(pid)
      assets = compiled_assets(source)
      Net::HTTP.start("127.0.0.1", 3000, nil, open_timeout: 5, read_timeout: 5, max_retries: 0) do |http|
        health = http.get("/up")
        raise Error, "startup web health response failed" unless health.code == "200" && !health.body.to_s.empty?

        assets.each do |path, digest|
          response = http.get(path)
          raise Error, "startup web health response failed" unless response.code == "200"
          if response.body.to_s.empty? || Digest::SHA256.hexdigest(response.body) != digest
            raise Error, "startup web compiled asset response does not match its build"
          end
        end
      end
    end

    private

    def compiled_assets(source)
      output, status = Open3.capture2("timeout", "--kill-after=2s", "30s", "bin/rails", "runner", ASSET_PROBE,
        chdir: source, err: File::NULL)
      line = output.lines.find { |entry| entry.start_with?("worker_assets:") }
      raise Error, "startup web compiled asset identity is unavailable" unless status.success? && line

      assets = JSON.parse(line.delete_prefix("worker_assets:"))
      unless assets.is_a?(Hash) && assets.keys.map { |path| File.extname(path) }.sort == %w[.css .js]
        raise Error, "startup web compiled asset identity is incomplete"
      end
      assets
    end

    def socket_path(path)
      File.expand_path(path, @workspace)
    end

    def socket_absent?(path, timeout)
      return true if path.bytesize > MAX_SOCKET_PATH_BYTES

      with_supervisor_socket(path, timeout) { false }
    rescue Errno::ENOENT, Errno::ECONNREFUSED
      true
    end

    def with_supervisor_socket(path, timeout)
      socket = Socket.new(Socket::AF_UNIX, Socket::SOCK_STREAM, 0)
      begin
        address = Socket.sockaddr_un(path)
        if socket.connect_nonblock(address, exception: false) == :wait_writable
          raise Error, "supervisor socket observation timed out" unless IO.select(nil, [ socket ], nil, timeout)

          errno = socket.getsockopt(Socket::SOL_SOCKET, Socket::SO_ERROR).int
          raise SystemCallError.new("supervisor socket", errno) unless errno.zero?
        end
        yield socket
      ensure
        socket.close
      end
    end

    def each_owned_process
      deadline = observation_deadline
      Dir.each_child(@proc_root) do |name|
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          raise Error, "process observation exceeded its finite bound"
        end
        next unless name.match?(/\A[1-9]\d*\z/)

        directory = File.join(@proc_root, name)
        yield directory if File.stat(directory).uid == Process.uid
      rescue Errno::ENOENT, Errno::ESRCH
        next
      end
    end

    def arguments(directory)
      bounded_bytes(File.join(directory, "cmdline")).split("\0").reject(&:empty?)
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-011 DEVELOPMENT-ENVIRONMENT-UPDATE-014
    def orphan_signing_environment
      journal = File.join(@workspace, "tmp/dev-worker-generations/current.json")
      return unless File.exist?(journal)

      state = WorkerAdmission.read_json(journal, private_file: true)
      return unless %w[bootstrap_starting starting].include?(state["phase"])
      return unless primary_socket_absent?

      paths = WorkerAdmission::RollingWorkerHandoff.readiness_paths(state.fetch("old_readiness"))
      workers = WorkerAdmission::RollingWorkerIdentity.snapshot(paths)
      server = verified_orphan_server(state, workers)
      return unless server
      verify_coverage(workers.values)
      web = orphan_web_processes(Integer(File.basename(server), 10))
      return unless web

      processes = [ server, *web ] + workers.values.map { |worker| File.join(@proc_root, worker.fetch("pid").to_s) }
      settings = processes.map { |directory| signing_variables(directory) }
      return unless settings.uniq.one? && WorkerAdmission::RollingWorkerIdentity.snapshot(paths) == workers
      return unless verified_orphan_server(state, workers) == server
      return unless orphan_web_processes(Integer(File.basename(server), 10)) == web

      settings.first
    rescue Error, SystemCallError, KeyError, TypeError, ArgumentError, JSON::ParserError
      nil
    end

    def verified_orphan_server(state, workers)
      if state["phase"] == "bootstrap_starting"
        return unless workers == state.fetch("bootstrap_originals") && orphan_can_retire?(workers)

        return tmux_server(workers.fetch("agent").fetch("pid"), "agent")
      end

      previous = state.fetch("previous_source")
      return unless previous.fetch("signing_digest").to_s.match?(/\A[0-9a-f]{64}\z/)

      workers.each_value do |worker|
        return unless worker.fetch("workspace") == previous.fetch("source") && worker.fetch("revision") == state.fetch("old_revision")

        check_source(worker, observation_deadline)
      end
      servers = []
      each_owned_process do |directory|
        next unless File.read(File.join(directory, "comm")).start_with?("tmux")
        next unless File.realpath(File.join(directory, "cwd")) == @workspace
        next unless File.basename(File.realpath(File.join(directory, "exe"))) == "tmux"

        servers << directory
      end
      return unless servers.one? && primary_socket_absent? && primary_supervisors.empty?

      server = servers.first
      workers.each do |role, worker|
        return unless tmux_server(worker.fetch("pid"), role) == server
      end
      server
    end

    def orphan_web_processes(server_pid)
      records = process_snapshot(observation_deadline)
      pane = unique_child(records, server_pid) do |directory|
        args = arguments(directory)
        args.size == 2 && args.first == "sh" && args.last.start_with?("/tmp/overmind-") && File.basename(args.last) == "web"
      end
      launcher = unique_child(records, pane) { |directory| arguments(directory) == %w[bash bin/dev-web] }
      listener = unique_child(records, launcher) do |directory|
        File.basename(File.realpath(File.join(directory, "exe"))).match?(/\Aruby(?:\d+(?:\.\d+)*)?\z/)
      end
      verify_listeners(listener)
      paths = [ pane, launcher, listener ].map { |pid| File.join(@proc_root, pid.to_s) }
      # Puma overwrites its process title and can erase the original environment.
      # In that case the verified web launcher supplies the web-side evidence.
      paths.pop unless bounded_bytes(File.join(paths.last, "environ")).include?("=")
      paths
    end

    def unique_child(records, parent)
      children = records.keys.select do |pid|
        next unless records.fetch(pid).fetch("parent") == parent

        directory = File.join(@proc_root, pid.to_s)
        File.stat(directory).uid == Process.uid && File.realpath(File.join(directory, "cwd")) == @workspace &&
          yield(directory) && process_stat(directory) == records.fetch(pid).slice("parent", "start_ticks")
      end
      raise Error, "primary web process identity is unknown" unless children.one?

      children.first
    end

    def signing_variables(directory)
      before = process_stat(directory)
      environment = process_environment(directory)
      raise Error, "signing process environment is unavailable" if environment.empty?
      raise Error, "signing process changed during observation" unless process_stat(directory) == before

      environment.slice(*SIGNING_VARIABLES)
    end

    def process_environment(directory)
      bounded_bytes(File.join(directory, "environ")).split("\0").each_with_object({}) do |entry, environment|
        name, value = entry.split("=", 2)
        next unless value
        raise Error, "ambiguous signing environment" if SIGNING_VARIABLES.include?(name) && environment.key?(name)

        environment[name] = value
      end
    end

    def primary_supervisors
      expected = socket_path(@environment.fetch("OVERMIND_SOCKET", ".overmind.sock"))
      sources = [ @workspace ]
      journal = File.join(@workspace, "tmp/dev-worker-generations/current.json")
      if File.exist?(journal)
        state = WorkerAdmission.read_json(journal, private_file: true)
        [ state, state.fetch("previous_source", {}) ].each do |record|
          sources << File.realpath(record.fetch("source")) if record["source"]
        end
      end
      matches = []
      each_owned_process do |directory|
        next unless sources.include?(File.realpath(File.join(directory, "cwd")))

        args = arguments(directory)
        next unless args[1] == "start" && File.basename(args.first) == "overmind"

        environment = process_environment(directory)
        socket = environment.fetch("OVERMIND_SOCKET", ".overmind.sock")
        args.each_cons(2) { |option, value| socket = value if %w[--socket -s].include?(option) }
        matches << [ args, environment ] if socket_path(socket) == expected
      rescue Errno::EACCES, Errno::EPERM
        next
      end
      matches
    end

    def wrapper_unchanged?(revision)
      return false unless revision.match?(/\A[0-9a-f]{40}\z/)

      output, status = Open3.capture2("timeout", "30s", "git", "-C", @workspace, "diff", revision,
        "--", "bin/dev-temporal-worker", err: File::NULL)
      status.success? && output.empty?
    end

    def parent_directory(pid)
      directory = File.join(@proc_root, pid.to_s)
      parent = WorkerAdmission.proc_stat_field(bounded_bytes(File.join(directory, "stat"), 4096), 1)
      File.join(@proc_root, Integer(parent, 10).to_s)
    end

    def tmux_server(pid, role)
      wrapper = parent_directory(pid)
      unless arguments(wrapper) == [ "bash", "bin/dev-temporal-worker", "--mode=#{role}" ] &&
          File.realpath(File.join(wrapper, "cwd")) == @workspace
        raise Error, "unknown worker wrapper"
      end
      pane = parent_directory(File.basename(wrapper))
      args = arguments(pane)
      unless args.size == 2 && args.first == "sh" && args.last.start_with?("/tmp/overmind-") &&
          File.basename(args.last) == "worker_#{role}"
        raise Error, "unknown worker pane"
      end
      server = parent_directory(File.basename(pane))
      unless File.stat(server).uid == Process.uid && File.realpath(File.join(server, "cwd")) == @workspace &&
          File.basename(File.realpath(File.join(server, "exe"))) == "tmux"
        raise Error, "unknown tmux server"
      end
      server
    end

    def process_exists?(worker)
      stat = bounded_bytes(File.join(@proc_root, worker.fetch("pid").to_s, "stat"), 4096)
      WorkerAdmission.proc_stat_field(stat, 0) != "Z" &&
        WorkerAdmission.proc_stat_field(stat, 19) == worker.fetch("process_start_ticks").to_s
    rescue Errno::ENOENT, Errno::ESRCH
      false
    end

    def verify_listeners(pid)
      listeners = File.readlines(File.join(@proc_root, "net/tcp")).drop(1).filter_map do |line|
        fields = line.split
        address, port = fields.fetch(1).split(":")
        if fields.fetch(3) == "0A" && Integer(port, 16) == 3000 && %w[00000000 0100007F].include?(address)
          "socket:[#{fields.fetch(9)}]"
        end
      end
      directory = File.join(@proc_root, pid.to_s, "fd")
      owned = Dir.children(directory).filter_map do |name|
        File.readlink(File.join(directory, name))
      rescue Errno::ENOENT
        next
      end
      if listeners.empty? || !(listeners - owned).empty?
        raise Error, "startup web listener is not owned by its service"
      end
    end
  end
end
