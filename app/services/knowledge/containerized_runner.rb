# frozen_string_literal: true

require "base64"
require "docker-api"
require "open3"
require "fileutils"
require "timeout"

module Knowledge
  # Runs knowledge collectors inside an isolated Docker container.
  #
  # Uses a two-step workspace setup:
  # 1. Clones the repo on the host into a tmpdir (shallow fetch of the
  #    target commit).
  # 2. Streams the clone as a tar archive into the container via the
  #    Docker API (archive_in_stream), which works correctly in DooD
  #    environments where bind-mounting host paths would fail because
  #    the host Docker daemon cannot see devcontainer filesystem paths.
  #
  # The container uses a Docker named volume at /workspace (not a bind
  # mount), matching the pattern in Containers::Provision.
  # No API keys or secrets are exposed — collectors are read-only analysis.
  #
  # @example
  #   Knowledge::ContainerizedRunner.call(
  #     project: project,
  #     commit_sha: "abc123",
  #     branch: "main"
  #   )
  class ContainerizedRunner
    class Error < StandardError; end
    class ContainerError < Error; end
    class ProvisionError < ContainerError; end
    # Host-side clone staging failure. Collector jobs retry this class through
    # their bounded policy because Git transport failures may be transient.
    class CloneError < Error; end
    # Deterministic clone failure that no retry can fix: rejected clone inputs.
    class InvalidCloneError < Error; end
    # A host-side Git command that exceeded its wall-clock budget. Distinct from
    # other clone failures so the collector job can retry it as transient
    # network/infrastructure failure instead of failing the collection (#6518).
    class CloneTimeoutError < CloneError; end
    class TimeoutError < ContainerError; end

    # Matches the agent container memory budget (Containers::Provision
    # defaults to 4GB). The routes collector runs `bundle install` and
    # boots the target Rails app via `bin/rails routes`, which deterministically
    # exceeded the previous 512MB cap and was killed by the cgroup OOM
    # killer (exit 137). Other collectors use far less memory but share
    # this container, so we size for the heaviest workload.
    CONTAINER_DEFAULTS = {
      # Knowledge collectors run read-only analysis tooling, never the
      # project's own runtime, so they always use the base image
      # (RDR-046 / POLYGLOT-TEST-004).
      image: Containers::ImageResolver::BASE_IMAGE,
      memory_bytes: 4 * 1024 * 1024 * 1024,  # 4GB
      cpu_quota: 100_000,                     # 1 CPU
      pids_limit: 200,
      timeout_seconds: 300,                   # 5 minutes
      workspace_mount: "/workspace",
      network_mode: "bridge"
    }.freeze

    COMMIT_SHA_PATTERN = /\A[0-9a-f]{40}\z/i
    PROJECT_NAME_PATTERN = %r{\A[a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+\z}
    ALLOWED_NETWORK_MODES = %w[none bridge].freeze
    HOST_FETCH_TIMEOUT_SECONDS = 5.minutes.to_i
    GIT_TERMINATE_GRACE_SECONDS = 1
    # Throttles lease renewal while streaming the repo tar so an unbounded
    # transfer for a large repository can't silently outlive
    # CollectorRun::CONTAINER_LEASE_DURATION before the next explicit renewal.
    LEASE_RENEWAL_INTERVAL = 2.minutes

    # Minimal database.yml stub written over the repo's copy so the routes
    # collector can boot the target Rails app regardless of the original
    # file's content.  Rails parses config/database.yml during boot even
    # when DATABASE_URL is set, so a broken YAML file (invalid syntax, ERB
    # referencing undefined variables, tabs instead of spaces, etc.)
    # prevents `bin/rails routes` from running.  The stub provides valid
    # YAML for all standard environments; DATABASE_URL=sqlite3::memory:
    # overrides the actual connection at runtime.
    DATABASE_YML_STUB = <<~YAML.freeze
      test:
        adapter: sqlite3
        database: ":memory:"
      development:
        adapter: sqlite3
        database: ":memory:"
      production:
        adapter: sqlite3
        database: ":memory:"
    YAML

    attr_reader :project, :commit_sha, :branch, :committed_at, :options, :host_repo_dir

    def initialize(project:, commit_sha:, branch: "main", committed_at: nil, options: {})
      @project = project
      @commit_sha = commit_sha
      @branch = branch
      @committed_at = committed_at
      @options = CONTAINER_DEFAULTS.merge(options)
      @container = nil
      @host_repo_dir = nil
      @network_connected = @options[:network_mode].to_s == "bridge"
    end

    def self.call(...)
      new(...).run
    end

    # Returns true when Docker is available and containerized execution is possible.
    def self.available?
      return false if ENV["COLLECTORS_USE_HOST"] == "true"

      Containers.backend.ping == "OK"
    rescue Excon::Error, Docker::Error::DockerError
      false
    end

    def run
      clone_repo_on_host!
      acquire_container_lease!
      provision_container!
      seed_workspace!
      disconnect_network_after_seeding! if @network_connected

      Knowledge::CollectorRunner.call(
        project: project,
        commit_sha: commit_sha,
        branch: branch,
        committed_at: committed_at,
        options: { container_runner: self }.merge(options.slice(:collector_types, :partial_collection,
          :resume_interrupted, :collector_cursor))
      )
    rescue StandardError => e
      # No-op once CollectorRunner has taken over the lease owner's run.
      @collector_run&.mark_failed_unless_started!(error: e.message)
      raise
    ensure
      cleanup!
    end

    # Temporarily connects the container to the bridge network so it can
    # reach the internet (e.g. for `bundle install`). Must be followed by
    # disconnect_network! before executing untrusted code.
    def connect_network!
      raise ContainerError, "Container not provisioned" unless @container
      return if @network_connected
      if options[:network_mode].to_s == "none"
        raise ContainerError, "Cannot connect network for containers provisioned with network_mode=none"
      end

      log("containerized_runner.network.connect")
      bridge = Containers.backend.get_network("bridge")
      bridge.connect(@container.id)
      @network_connected = true
    rescue Docker::Error::DockerError => e
      return @network_connected = true if network_already_connected_error?(e)

      raise ContainerError, "Failed to connect network: #{e.message}"
    end

    # Disconnects the container from the bridge network, restoring full
    # network isolation before running untrusted code.
    def disconnect_network!
      raise ContainerError, "Container not provisioned" unless @container
      return unless @network_connected

      log("containerized_runner.network.disconnect")
      bridge = Containers.backend.get_network("bridge")
      bridge.disconnect(@container.id)
      @network_connected = false
    rescue Docker::Error::DockerError, Excon::Error => e
      return @network_connected = false if network_not_connected_error?(e)

      raise ContainerError, "Failed to disconnect network: #{e.message}"
    end

    # Executes a command inside the collector container and returns stdout.
    # Uses a watchdog thread that stops the container to unblock a stuck exec
    # stream — matching the pattern in Containers::Provision#execute.
    #
    # @param command [String, Array<String>] Command to execute
    # @param timeout [Integer] Timeout in seconds
    # @return [String] stdout output
    # @raise [ContainerError] when command fails
    # @raise [TimeoutError] when command exceeds timeout
    def execute(command, timeout: nil, env: {})
      raise ContainerError, "Container not provisioned" unless @container

      renew_container_lease!

      timeout ||= options[:timeout_seconds]
      cmd_array = command.is_a?(Array) ? command : [ "sh", "-c", command ]
      exec_options = { wait: timeout }
      exec_options[:Env] = env.map { |key, value| "#{key}=#{value}" } if env.present?
      mutex = Mutex.new
      exec_completed = false
      timed_out = false

      watchdog = start_exec_watchdog(timeout, mutex) do
        mutex.synchronize do
          unless exec_completed
            timed_out = true
            true
          end
        end
      end

      begin
        result = Containers.backend.exec_in_container(@container, cmd_array, **exec_options)
      rescue Docker::Error::DockerError => e
        raise TimeoutError, "Command timed out after #{timeout} seconds" if mutex.synchronize { timed_out }
        raise ContainerError, "Command execution failed: #{e.message}"
      ensure
        mutex.synchronize { exec_completed = true }
        stop_watchdog(watchdog)
      end

      raise TimeoutError, "Command timed out after #{timeout} seconds" if mutex.synchronize { timed_out }

      stdout = Array(result[0]).join
      stderr = redact_secrets(Array(result[1]).join, env)
      exit_code = result[2]

      unless exit_code == 0
        raise ContainerError,
          "Command failed (exit #{exit_code}): #{stderr.first(500)}"
      end

      stdout
    end

    private

    # @spec KNOWLEDGE-016
    def clone_repo_on_host!
      validate_commit_sha!(commit_sha)
      validate_project_name!(project.full_name)

      log("containerized_runner.clone.start", commit_sha: commit_sha)

      @host_repo_dir = Dir.mktmpdir("paid-collector-")
      url = "https://github.com/#{project.full_name}.git"

      run_host_git("init", @host_repo_dir)
      run_host_git("-C", @host_repo_dir, "remote", "add", "origin", url)
      token = project.github_credential.presence
      run_host_git("-C", @host_repo_dir, "fetch", "--depth", "1", "origin", commit_sha,
        timeout: HOST_FETCH_TIMEOUT_SECONDS, env: fetch_environment(url, token), token: token)
      run_host_git("-C", @host_repo_dir, "checkout", "FETCH_HEAD")

      # Ensure the container's agent user can read the bind-mounted directory.
      FileUtils.chmod(0o755, @host_repo_dir)

      log("containerized_runner.clone.success")
    rescue Error
      raise
    rescue => e
      cleanup_host_repo!
      raise CloneError, "Failed to clone repo: #{e.message}"
    end

    # @spec KNOWLEDGE-017
    def provision_container!
      log("containerized_runner.provision.start")

      create_workspace_volume!
      @container = Containers.backend.create_container(container_config)
      Containers.backend.start_container(@container)

      log("containerized_runner.provision.success", container_id: @container.id)
    rescue Docker::Error::DockerError, Excon::Error => e
      cleanup!
      raise ProvisionError, "Failed to provision collector container: #{e.message}"
    end

    # The collector run is the durable lifecycle identity already used for
    # collection retry and serialization. A container carries its exact lease,
    # rather than relying on its age or Docker's running state.
    # @spec KNOWLEDGE-019
    def acquire_container_lease!
      collector_run.acquire_container_lease!(host: Containers.backend.identifier).tap do |token|
        @container_lease_token = token
      end
    rescue CollectorRun::ContainerLeaseUnavailable => e
      # A retained lease self-clears within CONTAINER_LEASE_DURATION. The
      # ProvisionError retry policy waits long enough for a later attempt to
      # acquire it after worker loss or a failed cleanup.
      raise ProvisionError, "Failed to acquire collector container lease: #{e.message}"
    end

    def renew_container_lease!
      return if collector_run.renew_container_lease!(token: @container_lease_token)

      raise ContainerError, "Collector container lease was lost"
    end

    def collector_run
      @collector_run ||= begin
        project_version = ProjectVersion.create_or_find_by!(project: project, commit_sha: commit_sha) do |version|
          version.branch = branch
          version.committed_at = committed_at
        end
        CollectorRun.create_or_find_by!(project_version: project_version, collector_type: container_lifecycle_type)
      end
    end

    # The lease lives on a real collector's run, which CollectorRunner
    # transitions out of "pending" once collection starts. A synthetic row
    # would stay pending and block staleness re-collection for the version.
    def container_lifecycle_type
      Array(options[:collector_types]).first&.to_s || Knowledge::CollectorRunner.registry.keys.first ||
        raise(ArgumentError, "no knowledge collectors registered")
    end

    # Creates a Docker named volume for the workspace. Named volumes are
    # managed by the Docker daemon and work correctly in DooD environments
    # where bind-mounting host paths would fail.
    def create_workspace_volume!
      @workspace_volume = "paid-collector-#{project.id}-#{SecureRandom.hex(4)}"
      Containers.backend.create_volume(
        @workspace_volume,
        "Labels" => {
          "paid.managed" => "true",
          "paid.resource" => "collector_volume",
          "paid.project_id" => project.id.to_s,
          "paid.created_at" => Time.current.iso8601
        }
      )
    end

    # Copies the host-side clone into the container via the Docker API.
    # This works in DooD because archive_in_stream sends a tar over the
    # API socket rather than relying on filesystem path visibility.
    # The tar output is streamed directly to Docker to avoid buffering
    # the entire archive in memory.
    # @spec KNOWLEDGE-017, KNOWLEDGE-018
    def seed_workspace!
      stream_repo_tar_to_container!

      workspace = options[:workspace_mount]
      writable_paths = [ "#{workspace}/log", "#{workspace}/tmp" ]

      # Force root ownership so the agent user cannot restore write
      # permissions (they don't own the files). Tar preserves uid/gid
      # from the host clone, which may be a non-root user, so an
      # explicit chown is required.
      exec_setup!([ "chown", "-R", "root:root", workspace ], "set workspace ownership")

      # Rails route collection boots its logger and temporary-file writers.
      # Create their writable paths before sealing the source tree.
      exec_setup!([ "mkdir", "-p", *writable_paths ], "create Rails writable directories")

      # Replace the existing non-symlink Rails database configuration before sealing.
      write_database_yml_stub!(workspace)

      # Set read + execute (for directories) for all users so the agent can
      # read the codebase for analysis. Collectors should write only to
      # the size-limited tmpfs locations (/tmp, /home/agent/.cache) and
      # the Rails writable dirs granted below.
      exec_setup!([ "chmod", "-R", "a=rX", workspace ], "set workspace permissions")

      # Grant the agent user ownership + write access to log/ and tmp/ only.
      # The rest of /workspace remains read-only so the agent cannot mutate
      # source code it analyzes. These two dirs are the minimal set required
      # for Rails to boot cleanly during collection; any pre-existing
      # contents (unusual for log/tmp, which are typically gitignored) are
      # also re-owned to agent so Rails can rotate/truncate them.
      # Set the mode while root still owns the paths, avoiding a non-owner
      # chmod (which requires CAP_FOWNER) after handing them to the agent.
      exec_setup!([ "chmod", "-R", "u+rwX", *writable_paths ], "grant Rails writable directory permissions")
      exec_setup!([ "chown", "-R", "agent:agent", *writable_paths ], "set Rails writable directory ownership")
    rescue Docker::Error::DockerError, Excon::Error => e
      raise ProvisionError, "Failed to seed workspace: #{e.message}"
    rescue Errno::ENOENT => e
      raise ContainerError, "Failed to seed workspace: #{e.message}"
    end

    # @spec KNOWLEDGE-017
    def disconnect_network_after_seeding!
      disconnect_network!
    rescue ContainerError => e
      raise ProvisionError, e.message
    end

    # Runs a workspace setup command as root and raises ProvisionError on
    # non-zero exit or Docker fault, so the collector jobs' bounded retry
    # policy applies to transient failures during seeding. Centralizes the
    # exec+check pattern so the order and error shape of seed_workspace! is
    # easy to read at a glance.
    # @spec KNOWLEDGE-017
    # @spec KNOWLEDGE-018
    # @spec KNOWLEDGE-019
    def exec_setup!(command, failing_action)
      renew_container_lease!
      Containers::ExecTrustedSetup.call(container: @container, command: command, backend: Containers.backend)
    rescue Docker::Error::DockerError, Excon::Error => e
      stderr = e.stderr.to_s.strip.first(200) if e.is_a?(Containers::ExecTrustedSetup::ExecutionError)
      message = "Failed to #{failing_action}: #{e.message}"
      message << " stderr: #{stderr}" if stderr.present?
      raise ProvisionError, message
    end

    def write_database_yml_stub!(workspace)
      stub_content = DATABASE_YML_STUB.chomp
      exec_setup!(
        [
          "sh", "-c",
          "if [ -f '#{workspace}/config/database.yml' ] && [ ! -L '#{workspace}/config/database.yml' ]; then " \
          "cat > '#{workspace}/config/database.yml' <<'STUB'\n#{stub_content}\nSTUB\nfi"
        ],
        "write database.yml stub"
      )
    end

    # @spec KNOWLEDGE-019
    def stream_repo_tar_to_container!
      next_lease_renewal_at = Time.current + LEASE_RENEWAL_INTERVAL
      Open3.popen3("tar", "-cf", "-", "-C", @host_repo_dir, ".") do |_stdin, stdout, stderr, wait_thr|
        stdout.binmode
        @container.archive_in_stream(options[:workspace_mount]) do
          if Time.current >= next_lease_renewal_at
            renew_container_lease!
            next_lease_renewal_at = Time.current + LEASE_RENEWAL_INTERVAL
          end
          stdout.read(8192).to_s
        end
        status = wait_thr.value
        unless status.success?
          error_output = stderr.read.to_s.strip
          snippet = error_output.lines.first(10).join[0, 500] unless error_output.empty?
          message = +"tar failed (exit #{status.exitstatus})"
          message << " stderr: #{snippet}" if snippet
          raise ContainerError, message
        end
      end
    end

    def container_config
      {
        "Image" => options[:image],
        "name" => container_name,
        "User" => "agent",
        "HostConfig" => host_config,
        "Env" => environment_variables,
        "WorkingDir" => options[:workspace_mount],
        "Labels" => {
          "paid.resource" => "collector_container",
          "paid.project_id" => project.id.to_s,
          "paid.collector_run_id" => collector_run.id.to_s,
          "paid.collector_lease_token" => @container_lease_token,
          "paid.collector_host" => Containers.backend.identifier
        },
        "Tty" => false,
        "OpenStdin" => false,
        "Cmd" => [ "tail", "-f", "/dev/null" ]
      }
    end

    def host_config
      {
        "ReadonlyRootfs" => true,
        "CapDrop" => [ "ALL" ],
        "SecurityOpt" => [ "no-new-privileges:true" ],
        "Memory" => options[:memory_bytes],
        "MemorySwap" => options[:memory_bytes],
        "CpuPeriod" => 100_000,
        "CpuQuota" => options[:cpu_quota],
        "PidsLimit" => options[:pids_limit],
        # /tmp must be `exec` because `bundle install` builds native gem
        # extensions there. mkmf's try_link verifies the produced binary
        # with File.executable?, which returns false on a noexec mount —
        # producing a misleading "compiler failed to generate an executable
        # file" error (see e.g. bigdecimal-4.1.1 extconf.rb). Docker's
        # default tmpfs flags include noexec, so it must be overridden.
        # /home/agent/.cache needs exec because some providers (e.g. GitHub Copilot)
        # download native Node.js addons (pty.node) into ~/.cache/copilot/pkg/ at
        # runtime; dlopen() requires mmap(PROT_EXEC), which fails on a noexec mount.
        #
        # /tmp size must fit the target repo's full gem set because the
        # routes collector sets BUNDLE_PATH=/tmp/bundle and unpacks every
        # gem there. Rails 8 apps commonly ship 300–600MB of gems, so the
        # previous 256MB limit produced ENOSPC during `bundle install`.
        # 2GB gives headroom for large gem sets and transient build files;
        # tmpfs is charged against the container memory cgroup (now 4GB).
        "Tmpfs" => {
          "/tmp" => "exec,size=#{2 * 1024 * 1024 * 1024},mode=1777",
          "/home/agent/.cache" => "exec,size=#{128 * 1024 * 1024},mode=0755"
        },
        "Binds" => [
          "#{@workspace_volume}:#{options[:workspace_mount]}:rw"
        ],
        "NetworkMode" => validated_network_mode
      }
    end

    # No API keys, no proxy URLs — collectors are read-only analysis.
    def environment_variables
      [
        "HOME=/home/agent",
        "PROJECT_ID=#{project.id}"
      ]
    end

    def container_name
      "paid-collector-#{project.id}-#{SecureRandom.hex(4)}"
    end

    def validated_network_mode
      mode = options[:network_mode].to_s
      unless ALLOWED_NETWORK_MODES.include?(mode)
        raise ContainerError, "Invalid network_mode: #{mode.inspect}"
      end

      mode
    end

    def validate_commit_sha!(sha)
      return if COMMIT_SHA_PATTERN.match?(sha.to_s)

      raise InvalidCloneError, "Invalid commit SHA: #{sha.inspect}"
    end

    def validate_project_name!(name)
      return if PROJECT_NAME_PATTERN.match?(name.to_s)

      raise InvalidCloneError, "Invalid project name: #{name.inspect}"
    end

    # @spec KNOWLEDGE-020
    def fetch_environment(url, token)
      return unless token

      {
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "http.#{url}.extraHeader",
        "GIT_CONFIG_VALUE_0" => "Authorization: Basic #{Base64.strict_encode64("x-access-token:#{token}")}",
        "GIT_TERMINAL_PROMPT" => "0"
      }
    end

    # @spec KNOWLEDGE-018
    def run_host_git(*args, timeout: 30, env: nil, token: nil)
      stdout, stderr, status = capture_host_git([ "git", *args ], timeout: timeout, env: env)

      unless status&.success?
        output = stderr.presence || stdout.presence || "no output"
        if token
          output = output.gsub(env.fetch("GIT_CONFIG_VALUE_0").delete_prefix("Authorization: Basic "), "[REDACTED]")
          output = output.gsub(token, "[REDACTED]")
        end
        raise CloneError, "git #{args.join(" ")} failed (exit #{status&.exitstatus}): #{output.first(500)}"
      end

      stdout
    end

    # Runs a host-side Git command under a wall-clock budget. A thread-level
    # timeout alone interrupts only this thread and strands the Git process
    # inside the temporary checkout the caller removes, so on expiry — or any
    # other interrupt such as the job-level perform timeout — the Git process
    # group is terminated before the error propagates (#6518).
    # @spec KNOWLEDGE-016
    def capture_host_git(argv, timeout:, env:)
      stdout_str = +""
      stderr_str = +""
      status = nil

      Open3.popen3(*[ env ].compact, *argv, pgroup: true) do |stdin, stdout, stderr, wait_thr|
        stdin.close
        readers = [ spawn_host_git_reader(stdout, stdout_str), spawn_host_git_reader(stderr, stderr_str) ]

        begin
          Timeout.timeout(timeout) do
            status = wait_thr.value
            readers.each(&:join)
          end
        rescue Timeout::Error
          terminate_host_git_process_group(wait_thr.pid)
          raise CloneTimeoutError, "#{argv.join(" ")} timed out after #{timeout} seconds"
        rescue StandardError
          terminate_host_git_process_group(wait_thr.pid)
          raise
        ensure
          close_host_git_stream(stdout)
          close_host_git_stream(stderr)
          readers.each { |reader| join_host_git_reader(reader) }
        end
      end

      [ stdout_str, stderr_str, status ]
    end

    def spawn_host_git_reader(stream, buffer)
      Thread.new do
        Thread.current.report_on_exception = false
        buffer << stream.read.to_s
      rescue IOError
        # Stream closed during timeout cleanup — expected
      end
    end

    def close_host_git_stream(stream)
      stream.close unless stream.closed?
    end

    def join_host_git_reader(reader)
      return if reader.join(5)

      reader.kill
      reader.join
    end

    # TERM-then-KILL of the spawned process group, mirroring the teardown
    # Knowledge::BaseCollector applies to timed-out collector commands.
    def terminate_host_git_process_group(pid)
      pgid = Process.getpgid(pid)
      Process.kill("TERM", -pgid)
      sleep GIT_TERMINATE_GRACE_SECONDS
      Process.kill("KILL", -pgid)
    rescue Errno::ESRCH, Errno::EPERM
      # Process already exited or cannot be signaled
    end

    # Starts a watchdog thread that stops the container to unblock a stuck exec
    # stream after the timeout elapses — matching the pattern in
    # Containers::Provision#execute.
    def start_exec_watchdog(timeout, mutex)
      return nil unless timeout

      Thread.new do
        sleep(timeout)
        should_stop = yield
        next unless should_stop

        begin
          Containers.backend.stop_container(@container, timeout: 0) if @container
        rescue Docker::Error::DockerError
          # Container may already be stopped
        end
      end
    end

    def stop_watchdog(watchdog)
      return unless watchdog&.alive?

      watchdog.kill
      watchdog.join(1)
    end

    def redact_secrets(text, env)
      return text if text.blank? || env.blank?

      redacted = text.dup
      secret_values_for(env).each do |secret|
        redacted.gsub!(secret, "[REDACTED]")
      end
      redacted.gsub!(%r{x-access-token:[^@/\s]+@github\.com}, "x-access-token:[REDACTED]@github.com")
      redacted
    end

    def secret_values_for(env)
      env.each_with_object([]) do |(key, value), secrets|
        if key.match?(/TOKEN|PASSWORD|SECRET|CREDENTIAL/i)
          secrets << value
          next
        end

        secrets << Regexp.last_match(1) if value.to_s.match(%r{x-access-token:([^@/\s]+)})
      end.compact.uniq
    end

    def network_already_connected_error?(error)
      error.message.match?(/already exists in network bridge|endpoint with name .* already exists in network bridge/i)
    end

    def network_not_connected_error?(error)
      error.message.match?(/is not connected to network bridge|endpoint .* not found/i)
    end

    def cleanup!
      container_removed = cleanup_container!
      cleanup_workspace_volume!
      cleanup_host_repo!
      # Only release the lease once the container is confirmed gone. A
      # surviving container still carries this exact token in its labels, so
      # retaining the lease lets a later janitor sweep match the owner and
      # remove the abandoned container after expiry. Clearing the token here
      # would orphan the container permanently (its label could never match).
      release_container_lease! if container_removed
    end

    # Returns true when the container is confirmed removed (including when it
    # was never provisioned or is already gone), false when deletion failed
    # transiently and the container may still be running.
    def cleanup_container!
      return true unless @container

      log("containerized_runner.cleanup.start", container_id: @container.id)
      begin
        Containers.backend.stop_container(@container, timeout: 5)
      rescue Docker::Error::DockerError, Excon::Error
        # Container may already be stopped
      end
      begin
        Containers.backend.delete_container(@container, force: true)
      rescue Docker::Error::NotFoundError
        # Container already removed — deletion is confirmed.
      rescue Docker::Error::DockerError, Excon::Error => e
        log_container_cleanup_retained(e)
        return false
      end
      @container = nil
      log("containerized_runner.cleanup.success")
      true
    end

    def release_container_lease!
      return unless @container_lease_token

      collector_run.release_container_lease!(token: @container_lease_token)
    end

    def log_container_cleanup_retained(error)
      Rails.logger.warn(
        message: "knowledge.containerized_runner.cleanup_container.retained",
        project_id: project.id,
        commit_sha: commit_sha,
        container_id: @container&.id,
        error_class: error.class.name,
        error_message: error.message
      )
    end

    def cleanup_workspace_volume!
      return unless @workspace_volume

      Containers.backend.delete_volume(Containers.backend.get_volume(@workspace_volume), force: true)
    rescue Docker::Error::NotFoundError
      # Volume already removed
    rescue Docker::Error::DockerError, Excon::Error => e
      Rails.logger.warn(
        message: "knowledge.containerized_runner.cleanup_workspace_volume.failed",
        project_id: project.id,
        commit_sha: commit_sha,
        workspace_volume: @workspace_volume,
        error_class: e.class.name,
        error_message: e.message
      )
    ensure
      @workspace_volume = nil
    end

    def cleanup_host_repo!
      return unless @host_repo_dir

      FileUtils.rm_rf(@host_repo_dir)
    ensure
      @host_repo_dir = nil
    end

    def log(message, **metadata)
      Rails.logger.info(
        message: "knowledge.#{message}",
        project_id: project.id,
        commit_sha: commit_sha,
        **metadata
      )
    end
  end
end
