# frozen_string_literal: true

require "stringio"

module Containers
  # Executes one application text command in a disposable container. It never
  # mounts a checkout or the Rails workspace; credentials arrive only as exec
  # environment for the selected command and disappear with the container.
  class StandaloneTextExecutor
    class DeadlineExceeded < StandardError; end

    MAX_OUTPUT_BYTES = 2 * 1024 * 1024
    MAX_INPUT_BYTES = 1024 * 1024
    # Linux caps a single execve argument or environment string at MAX_ARG_STRLEN
    # (128 KiB), so any env entry larger than this fails inside Docker exec even
    # when the aggregate input stays within MAX_INPUT_BYTES. Values that must
    # reach the command travel on the upgraded exec stdin stream instead (see
    # #input_payload); caller env entries stay in exec env and are rejected
    # above this conservative per-entry bound, leaving headroom for the
    # "NAME=" prefix and NUL terminator.
    MAX_ENV_ENTRY_BYTES = 64 * 1024
    CLEANUP_MARGIN = 5
    ROTATION_PERSISTENCE_TIMEOUT = CLEANUP_MARGIN
    STANDALONE_TEXT_MAX_LIFETIME = 10.minutes
    DEFAULTS = {
      image: Containers::ImageResolver::BASE_IMAGE,
      memory_bytes: 1024 * 1024 * 1024,
      cpu_quota: 100_000,
      pids_limit: 100
    }.freeze
    DIAGNOSTIC_FIELDS = %i[
      process_exit_code termination_signal oom_killed memory_peak_bytes memory_limit_bytes
      memory_baseline_bytes memory_observed_peak_anon_bytes memory_observed_peak_file_bytes
      memory_observed_peak_shmem_bytes command_bytes argv_bytes environment_bytes preparation_bytes stdin_bytes diagnostic_status
    ].freeze
    READ_DIAGNOSTIC = "import sys; sys.stdout.buffer.write(open(sys.argv[1], 'rb').read(4097))".freeze
    OUTPUT_LIMIT_EXIT_CODE = 86
    MATERIALIZE_COMMAND = <<~'PYTHON'.freeze
      import json, os, pathlib, selectors, signal, subprocess, sys, threading, urllib.request

      def write_file(name, content, allowed_roots, mode=0o600):
          path = pathlib.Path(os.path.realpath(os.path.expanduser(name)))
          if not path.is_absolute() or not any(path == root or root in path.parents for root in allowed_roots):
              raise ValueError("materialized file path is outside its allowed roots")
          path.parent.mkdir(parents=True, exist_ok=True)
          path.write_text(content, encoding="utf-8")
          path.chmod(mode)

      header = json.loads(sys.stdin.buffer.readline())
      expected_bytes = int(header.get("stdin_bytes", 0))
      stdin_data = sys.stdin.buffer.read(expected_bytes)
      if len(stdin_data) != expected_bytes:
          raise EOFError("isolated text input ended before the declared length")

      environment = os.environ.copy()
      material = {}
      if "PAID_CREDENTIAL_IDENTITY" in os.environ:
          request = urllib.request.Request(
              os.environ["PAID_CREDENTIAL_URL"],
              data=b"",
              headers={"Authorization": "Bearer " + os.environ["PAID_CREDENTIAL_IDENTITY"]},
          )
          with urllib.request.urlopen(request, timeout=10) as response:
              material = json.load(response)
          for name, content in material.get("files", {}).items():
              write_file(name, content, [pathlib.Path("/home/agent")])
          environment.update({str(key): str(value) for key, value in material.get("env", {}).items()})
      for write in header.get("preparation", []):
          mode = write["mode"] if write.get("mode") is not None else 0o600
          write_file(write["path"], write["content"], [pathlib.Path("/home/agent"), pathlib.Path("/tmp")], mode)
      receipt = material.get("materialization_receipt")
      if receipt:
          write_file(receipt["path"], receipt["content"], [pathlib.Path("/home/agent")])

      command = header["command"]
      limit = int(os.environ["PAID_MAX_OUTPUT_BYTES"])
      for name in ("PAID_CREDENTIAL_URL", "PAID_CREDENTIAL_IDENTITY", "PAID_MAX_OUTPUT_BYTES"):
          environment.pop(name, None)
      environment_bytes = sum(len(os.fsencode(name)) + len(os.fsencode(value)) + 2 for name, value in environment.items())
      def memory_value(name):
          try:
              return int(pathlib.Path("/sys/fs/cgroup/" + name).read_text().strip())
          except (OSError, ValueError):
              return None

      def oom_kills():
          try:
              values = dict(line.split() for line in pathlib.Path("/sys/fs/cgroup/memory.events").read_text().splitlines())
              return int(values["oom_kill"])
          except (OSError, ValueError, KeyError):
              return None

      def memory_components():
          try:
              values = dict(line.split() for line in pathlib.Path("/sys/fs/cgroup/memory.stat").read_text().splitlines())
              return {name: int(values[name]) if name in values else None for name in ("anon", "file", "shmem")}
          except (OSError, ValueError):
              return {"anon": None, "file": None, "shmem": None}

      def observe_component_peaks(peaks):
          for name, value in memory_components().items():
              if value is not None:
                  peaks[name] = max(peaks.get(name) or 0, value)

      oom_before = oom_kills()
      memory_baseline = memory_value("memory.current")
      component_peaks = memory_components()
      process = subprocess.Popen(command, env=environment, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
      sampling_complete = threading.Event()
      def sample_memory():
          while not sampling_complete.wait(0.05):
              observe_component_peaks(component_peaks)
      sampler = threading.Thread(target=sample_memory, daemon=True)
      sampler.start()
      def feed_stdin():
          try:
              process.stdin.write(stdin_data)
              process.stdin.close()
          except BrokenPipeError:
              pass
      threading.Thread(target=feed_stdin, daemon=True).start()
      selector = selectors.DefaultSelector()
      selector.register(process.stdout, selectors.EVENT_READ, sys.stdout.buffer)
      selector.register(process.stderr, selectors.EVENT_READ, sys.stderr.buffer)
      written = 0
      exceeded = False
      while selector.get_map():
          for key, _ in selector.select():
              chunk = key.fileobj.read1(65536)
              if not chunk:
                  selector.unregister(key.fileobj)
                  continue
              remaining = limit - written
              if remaining > 0:
                  key.data.write(chunk[:remaining])
                  key.data.flush()
                  written += min(len(chunk), remaining)
              if len(chunk) > remaining:
                  exceeded = True
                  os.killpg(process.pid, signal.SIGKILL)
                  selector.close()
                  break
          if exceeded:
              break
      process.wait()
      sampling_complete.set()
      sampler.join(0.1)
      observe_component_peaks(component_peaks)
      if process.returncode != 0 and header.get("diagnostic_path"):
          oom_after = oom_kills()
          receipt = {
              "exec_exit_code": 86 if exceeded else process.returncode & 255,
              "process_exit_code": process.returncode,
              "termination_signal": -process.returncode if process.returncode < 0 else None,
              "memory_peak_bytes": memory_value("memory.peak"),
              "memory_limit_bytes": memory_value("memory.max"),
              "memory_baseline_bytes": memory_baseline,
              "memory_observed_peak_anon_bytes": component_peaks["anon"],
              "memory_observed_peak_file_bytes": component_peaks["file"],
              "memory_observed_peak_shmem_bytes": component_peaks["shmem"],
              "command_bytes": header.get("command_bytes"),
              "argv_bytes": header.get("argv_bytes"),
              "environment_bytes": environment_bytes,
              "preparation_bytes": header.get("preparation_bytes"),
              "stdin_bytes": header.get("stdin_bytes"),
          }
          if oom_before is not None and oom_after is not None and oom_after >= oom_before:
              receipt["oom_killed"] = oom_after > oom_before
          try:
              descriptor = os.open(header["diagnostic_path"], os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
              with os.fdopen(descriptor, "w") as stream:
                  json.dump(receipt, stream)
          except OSError:
              pass
      sys.exit(86 if exceeded else process.returncode)
    PYTHON

    attr_reader :diagnostics

    # @spec LLM-ROUTING-006
    def self.memory_limit_for(agent_run)
      return DEFAULTS[:memory_bytes] unless agent_run && AgentRuns::RecheckIssueEligibility.acceptance_audit_run?(agent_run)

      resources = agent_run.external_metadata["requested_resources"]
      reserved = resources["memory_bytes"] if resources.is_a?(Hash)
      return DEFAULTS[:memory_bytes] unless reserved.is_a?(Integer) && reserved.positive?

      [ reserved, 4.gigabytes ].min
    end

    def initialize(account:, runner:, timeout:, agent_run: nil, deadline: nil, cleanup_deadline: nil, clock: Process.method(:clock_gettime))
      @account = account
      @runner = runner
      @memory_bytes = self.class.memory_limit_for(agent_run)
      @timeout = timeout.to_i
      @deadline = deadline
      @cleanup_deadline = cleanup_deadline || deadline
      @clock = clock
    end

    def execute(command, timeout: nil, env: {}, preparation: nil, stdin_data: nil, output_observer: nil, **) # @spec CONTAINER-RUNTIME-077 LLM-ROUTING-003 LLM-ROUTING-005 LLM-ROUTING-006 LLM-ROUTING-013 LLM-ROUTING-016
      @diagnostics = nil
      @diagnostic_path = "/tmp/paid-text-diagnostic-#{SecureRandom.hex(12)}.json"
      validate_input_size!(command, env, preparation, stdin_data)
      raise AgentHarness::TimeoutError, "Isolated text request timed out" if deadline_expired?

      provision! unless @container
      timeout = bounded_timeout(timeout)
      raise AgentHarness::TimeoutError, "Isolated text request timed out" unless timeout.positive?

      if runner.runner_key == "codex"
        @codex_execution_credential = rotating_subscription_credential
        @codex_materialization_id = SecureRandom.uuid
      end

      with_execution_credential_lease(timeout: execution_credential_lease_timeout(timeout)) do
        execution_env = materialized_env(env)
        timeout = bounded_timeout(timeout)
        raise AgentHarness::TimeoutError, "Isolated text request timed out" unless timeout.positive?

        run(materialized_command, timeout: timeout, env: execution_env,
          input: input_payload(command, preparation, stdin_data), output_observer: output_observer)
      end
    rescue DeadlineExceeded
      close
      raise AgentHarness::TimeoutError, "Isolated text request timed out"
    rescue StandardError
      close
      raise
    end

    def close
      harvest_managed_credential if @container
    ensure
      cleanup!
    end

    def which(binary)
      result = execute([ "sh", "-c", "command -v -- #{Shellwords.escape(binary.to_s)}" ])
      result.stdout.strip.presence if result.exit_code.zero?
    end

    def available?(binary)
      which(binary).present?
    end

    private

    attr_reader :account, :runner

    def validate_input_size!(command, env, preparation, stdin_data)
      validate_env_entry_sizes!(env)
      bytes = Array(command).sum { |part| part.to_s.bytesize } +
        env.sum { |key, value| key.to_s.bytesize + value.to_s.bytesize } + preparation_file_writes(preparation).to_json.bytesize +
        stdin_data.to_s.bytesize
      return if bytes <= MAX_INPUT_BYTES

      raise AgentHarness::ConfigurationError, "Isolated text request exceeded the #{MAX_INPUT_BYTES}-byte input limit"
    end

    def validate_env_entry_sizes!(env)
      oversized = env.find { |key, value| key.to_s.bytesize + value.to_s.bytesize > MAX_ENV_ENTRY_BYTES }
      return unless oversized

      raise AgentHarness::ConfigurationError,
        "Isolated text request env entry #{oversized.first} exceeded the #{MAX_ENV_ENTRY_BYTES}-byte per-entry exec limit"
    end

    def materialized_command
      [ "python3", "-c", MATERIALIZE_COMMAND ]
    end

    # Command, preparation, and stdin travel as one bounded stream.
    # Docker exec requires an upgraded connection to attach stdin reliably.
    def input_payload(command, preparation, stdin_data)
      input = stdin_data.to_s
      command = Array(command).map(&:to_s)
      preparation = preparation_file_writes(preparation)
      command_bytes = command.sum(&:bytesize)
      header = { "command" => command, "preparation" => preparation, "stdin_bytes" => input.bytesize,
                 "command_bytes" => command_bytes,
                 "argv_bytes" => command.sum { |argument| argument.bytesize + 1 },
                 "preparation_bytes" => preparation.sum { |write| write.fetch("content").to_s.bytesize },
                 "diagnostic_path" => @diagnostic_path }.to_json
      payload = header.dup.force_encoding(Encoding::BINARY)
      payload << "\n" << input.b
      StringIO.new(payload)
    end

    def preparation_file_writes(preparation)
      Array(preparation&.file_writes).map do |write|
        { "path" => write.path, "content" => write.content, "mode" => write.mode }
      end
    end

    def materialized_env(env)
      credential_keys = credential_env_keys(env)
      wrapped = env.except(*credential_keys).compact.merge(
        "PAID_MAX_OUTPUT_BYTES" => MAX_OUTPUT_BYTES.to_s
      )
      identity_options = { account: account, runner: runner, expires_in: credential_expires_in, env_keys: credential_keys }
      identity_options[:credential] = @claude_execution_credential if @claude_execution_credential
      identity_options[:credential] = @codex_execution_credential if @codex_execution_credential
      identity_options[:materialization_id] = @codex_materialization_id if @codex_execution_credential
      wrapped.merge(
        "PAID_CREDENTIAL_URL" => "#{Containers::ProxyUrl.resolve(backend: Containers.backend, restricted: false)}/api/proxy/standalone-text-credential",
        "PAID_CREDENTIAL_IDENTITY" => StandaloneTextCredential.issue(**identity_options)
      )
    end

    def credential_env_keys(env)
      return [] unless runner.api_key?

      provider = AgentHarness.provider_class(RunnerSupport.harness_runner_key_for(runner.runner_key).to_sym)
        .new(config: AgentHarness.build_config(RunnerSupport.harness_runner_key_for(runner.runner_key).to_sym))
      (provider.api_key_env_var_names + env.select { |_, value| value == runner.effective_api_secret }.keys).uniq
    end

    # Codex authenticates through the credential endpoint before its CLI starts.
    # Its refresh row lease never spans command execution.
    def with_execution_credential_lease(timeout: nil)
      return yield if runner.runner_key == "codex"

      with_managed_credential_lease(timeout: timeout) { yield }
    end

    def with_managed_credential_lease(timeout: nil)
      credential = runner.runner_key == "codex" ? @codex_execution_credential : rotating_subscription_credential
      return yield unless credential

      Runners::ManagedCredentialLifecycle.with_managed_auth_lease(runner_key: runner.runner_key,
        credential: credential, timeout: timeout || managed_credential_lease_timeout) do |lease|
        return yield lease unless runner.runner_key == "claude"

        refresh_options = { runner_key: "claude", lease_held: true }
        refresh_options[:timeout] = bounded_timeout(nil) if @deadline
        Runners::ManagedCredentialLifecycle.refresh_if_near_expiry!(credential, **refresh_options)
        raise AgentHarness::TimeoutError, "Isolated text request timed out" if deadline_expired?
        readiness = Runners::ManagedCredentialLifecycle.readiness(credential.reload, runner_key: "claude")
        unless readiness == :fresh
          message = readiness == :refreshable ? "Managed Claude renewal is temporarily unavailable" :
            "Managed Claude credential requires reconnecting"
          raise Runners::ManagedCredentialLifecycle::Error, message
        end
        @claude_execution_credential = credential
        @claude_execution_generation = credential.updated_at
        primary_error = nil
        begin
          yield lease
        rescue Exception => error
          primary_error = error
          raise
        ensure
          begin
            lease.ensure_owned!
            raw = read_managed_credential_rotation if @container
            persist_captured_rotation(credential, raw, lease) if raw
          rescue Docker::Error::DockerError, SystemCallError, DeadlineExceeded,
                 Runners::ManagedCredentialLifecycle::CredentialLeaseLostError
            raise unless primary_error

            log_harvest(Runners::ManagedCredentialLifecycle::Result.new(supported: true,
              performed: false, reason: "harvest_failed"), credential)
          ensure
            @claude_execution_credential = nil
          end
        end
      end
    end

    def managed_credential_lease_timeout
      return Runners::ManagedCredentialLifecycle::DEFAULT_LOCK_TIMEOUT_SECONDS unless @deadline

      [ @deadline - monotonic_now, 0 ].max
    end

    def execution_credential_lease_timeout(timeout)
      bounded_timeout(timeout) if @deadline
    end

    def harvest_managed_credential # @spec LLM-ROUTING-005 SUBSCRIPTION-RUNNER-AUTH-005
      return if runner.runner_key == "claude"

      credential = runner.runner_key == "codex" ? @codex_execution_credential : rotating_subscription_credential
      return unless credential

      with_managed_credential_lease(timeout: managed_credential_lease_timeout) do |lease|
        generation = materialized_credential_generation(credential)
        if runner.runner_key == "codex" && !generation
          log_harvest(Runners::ManagedCredentialLifecycle::Result.new(supported: true,
            performed: false, reason: "materialization_unverified"), credential)
          next
        end

        raw = read_managed_credential_rotation
        unless raw
          log_harvest(Runners::ManagedCredentialLifecycle::Result.new(supported: true,
            performed: false, reason: "harvest_failed"), credential)
          next
        end

        persist_captured_rotation(credential, raw, lease, expected_updated_at: generation)
      end
    rescue DeadlineExceeded
      defer_credential_harvest!(credential)
    rescue Runners::ManagedCredentialLifecycle::CredentialBusyError
      log_harvest(Runners::ManagedCredentialLifecycle::Result.new(supported: true,
        performed: false, reason: "harvest_failed"), credential)
    rescue Docker::Error::DockerError, SystemCallError
      log_harvest(Runners::ManagedCredentialLifecycle::Result.new(supported: true,
        performed: false, reason: "harvest_failed"), credential)
    end

    def materialized_credential_generation(credential)
      return unless runner.runner_key == "codex"

      stdout, _stderr, status = Containers.backend.exec_in_container(@container,
        [ "sh", "-lc", "cat #{StandaloneTextCredential::MATERIALIZATION_PATH}" ], user: "agent", **backend_deadline)
      return unless status.to_i.zero?

      receipt = StandaloneTextCredential.verify_materialization(Array(stdout).join)
      return unless receipt && receipt.values_at(:account_id, :runner_id, :credential_id, :materialization_id) ==
        [ account.id, runner.id, credential.id, @codex_materialization_id ]

      Time.iso8601(receipt.fetch(:credential_generation))
    rescue ArgumentError, KeyError
      nil
    end

    def read_managed_credential_rotation
      stdout, _stderr, status = Containers.backend.exec_in_container(@container,
        Runners::ManagedCredentialLifecycle.rotation_read_command(runner.runner_key), user: "agent",
        **backend_deadline)
      return nil unless status.to_i.zero?

      Array(stdout).join
    end

    # The request thread never interrupts a database write. It transfers the
    # captured rotation and its lockfile lease to a recovery thread, waits only
    # through the candidate deadline, and leaves recovery a fixed write budget.
    def persist_captured_rotation(credential, raw, lease, expected_updated_at: nil)
      lease.ensure_owned! if runner.runner_key == "claude"
      return persist_rotation(credential, raw, expected_updated_at: expected_updated_at) unless @deadline

      lease.transfer!
      thread = begin
        Thread.new do
          lease.ensure_owned! if runner.runner_key == "claude"
          persist_rotation(credential, raw, timeout: ROTATION_PERSISTENCE_TIMEOUT, expected_updated_at: expected_updated_at)
        ensure
          lease.release!
        end
      rescue ThreadError
        lease.release!
        raise
      end
      thread.join(remaining_deadline)
      defer_credential_harvest!(credential) if thread.alive?
    end

    def persist_rotation(credential, raw, timeout: nil, expected_updated_at: nil)
      result = TenantContext.with(account) do
        options = { runner_key: runner.runner_key, raw: raw, timeout: timeout }
        generation = expected_updated_at
        generation ||= @claude_execution_generation if runner.runner_key == "claude"
        options[:expected_updated_at] = generation if generation
        Runners::ManagedCredentialLifecycle.persist_rotation!(credential, **options)
      end
      log_harvest(result, credential)
    rescue StandardError
      log_harvest(Runners::ManagedCredentialLifecycle::Result.new(supported: true,
        performed: false, reason: "harvest_failed"), credential)
    end

    def rotating_subscription_credential
      return nil if runner.api_key?
      return nil unless Runners::ManagedCredentialLifecycle.rotating?(runner.runner_key)

      credential = Runners::ManagedCredentialLifecycle.credential_for(account:, runner_key: runner.runner_key)
      if runner.runner_key == "claude" && credential &&
          !ClaudeCredentials::Secret.parse(credential.token.to_s).native_credentials_json?
        return nil
      end
      credential
    end

    def log_harvest(result, credential)
      degraded = !result.performed? && result.reason != "no_rotated_credential"
      Rails.logger.public_send(degraded ? :warn : :info,
        message: "containers.standalone_text_executor.credential_harvest",
        runner_key: runner.runner_key, credential_id: credential.id, account_id: account.id,
        outcome: result.reason)
    end

    def provision!
      NetworkPolicy.ensure_network!(network: NetworkPolicy::INFRA_NETWORK_NAME, backend: Containers.backend, **backend_deadline)
      @container = Containers.backend.create_container(container_config, **backend_deadline)
      Containers.backend.start_container(@container, **backend_deadline)
      result = Containers::ExecTrustedSetup.call(container: @container,
        command: [ "sh", "-ec", "chown agent:agent /home/agent && stat -c '%u:%g' /home/agent" ],
        backend: Containers.backend, timeout: [ 30, backend_deadline.fetch(:deadline, 30) ].min)
      owner = Array(Array(result).first).join.match(/\A(\d+):(\d+)\s*\z/)
      raise AgentHarness::Error, "Isolated text home ownership unavailable" unless owner

      @agent_uid, @agent_gid = owner.captures.map(&:to_i)
    rescue Docker::Error::TimeoutError
      raise AgentHarness::TimeoutError, "Isolated text request timed out during provisioning"
    rescue Docker::Error::DockerError, NetworkPolicy::Error => e
      raise AgentHarness::ConfigurationError, "Unable to provision isolated text execution: #{e.message}"
    end

    def run(command, timeout:, env:, input:, output_observer:)
      timeout = bounded_timeout(timeout)
      raise AgentHarness::TimeoutError, "Isolated text request timed out" unless timeout.positive?

      diagnostic_deadline = monotonic_now + timeout
      timed_out = false
      finished = false
      mutex = Mutex.new
      completion = ConditionVariable.new
      watchdog = Thread.new do
        mutex.synchronize do
          completion.wait(mutex, timeout) unless finished
          timed_out = !finished
        end
        Containers.backend.stop_container(@container, timeout: 0, **backend_deadline) if timed_out
      rescue Docker::Error::DockerError
        nil
      end
      stdout = +""
      stderr = +""
      output_exceeded = false
      result = Containers.backend.exec_in_container_with_stdin(@container, command,
        wait: timeout, stdin: input, Env: env.map { |key, value| "#{key}=#{value}" }, **command_backend_deadline(timeout)) do |stream, chunk|
        output_observer&.call(stream, chunk)
        next if output_exceeded

        target = stream == :stderr ? stderr : stdout
        remaining = MAX_OUTPUT_BYTES - stdout.bytesize - stderr.bytesize
        target << chunk.to_s.byteslice(0, [ remaining, 0 ].max) if remaining.positive?
        next unless chunk.to_s.bytesize > remaining

        output_exceeded = true
        begin
          Containers.backend.stop_container(@container, timeout: 0, **backend_deadline)
        rescue Docker::Error::DockerError, DeadlineExceeded
          nil
        end
      end
      exit_code = Array(result).last
      mutex.synchronize do
        finished = true
        completion.broadcast
      end
      if output_exceeded
        raise AgentHarness::Error, "Isolated text request exceeded the #{MAX_OUTPUT_BYTES}-byte output limit"
      end
      if exit_code.to_i == OUTPUT_LIMIT_EXIT_CODE
        raise AgentHarness::Error, "Isolated text request exceeded the #{MAX_OUTPUT_BYTES}-byte output limit"
      end
      raise AgentHarness::TimeoutError, "Isolated text request timed out" if timed_out || exit_code.to_i == 124
      raise AgentHarness::Error, "Isolated text execution failed: exit status unavailable" if exit_code.nil?

      capture_failure_diagnostics(exit_code.to_i, deadline: diagnostic_deadline) unless exit_code.to_i.zero?
      AgentHarness::CommandExecutor::Result.new(stdout: stdout, stderr: stderr,
        exit_code: exit_code.to_i, duration: nil)
    rescue Docker::Error::TimeoutError
      raise AgentHarness::TimeoutError, "Isolated text request timed out"
    rescue Docker::Error::DockerError => e
      raise AgentHarness::TimeoutError, "Isolated text request timed out" if timed_out

      raise AgentHarness::Error, "Isolated text execution failed: #{e.message}"
    ensure
      mutex&.synchronize do
        finished = true
        completion&.broadcast
      end
      watchdog&.join(1)
    end

    # @spec LLM-ROUTING-014
    def capture_failure_diagnostics(exit_code, deadline:)
      @diagnostics = { diagnostic_status: "unavailable" }
      timeout = [ 1.0, deadline - monotonic_now ].min
      timeout = [ timeout, @deadline - monotonic_now ].min if @deadline
      if timeout <= 0
        @diagnostics[:diagnostic_status] = "deadline_exhausted"
        return
      end
      stdout, _stderr, status = Containers.backend.exec_in_container(@container,
        [ "python3", "-c", READ_DIAGNOSTIC, @diagnostic_path ], wait: timeout, deadline: timeout)
      raw = Array(stdout).join
      return unless status == 0 && raw.bytesize <= 4096

      receipt = JSON.parse(raw)
      return unless receipt.is_a?(Hash) && receipt["exec_exit_code"] == exit_code

      code = receipt["process_exit_code"]
      return unless code.is_a?(Integer) && (-64..255).cover?(code) && (code & 255) == exit_code

      @diagnostics = { diagnostic_status: "available", process_exit_code: code }
      @diagnostics[:termination_signal] = -code if code.negative? && receipt["termination_signal"] == -code
      @diagnostics[:oom_killed] = receipt["oom_killed"] if [ true, false ].include?(receipt["oom_killed"])
      (DIAGNOSTIC_FIELDS - %i[process_exit_code termination_signal oom_killed diagnostic_status]).each do |field|
        value = receipt[field.to_s]
        @diagnostics[field] = value if value.is_a?(Integer) && (0..1_000_000_000_000).cover?(value)
      end
    rescue AgentHarness::CancelledError
      raise
    rescue StandardError
      @diagnostics = { diagnostic_status: "unavailable" }
    ensure
      begin
        Rails.logger.info(message: "containers.standalone_text_executor.failure_diagnostic",
          account_id: account.id, runner_id: runner.id, exec_exit_code: exit_code, **@diagnostics)
      rescue StandardError
        nil
      end
    end

    def cleanup!
      return unless @container

      Containers.backend.stop_container(@container, timeout: 0, **backend_deadline(@cleanup_deadline))
    rescue Docker::Error::DockerError
      nil
    rescue DeadlineExceeded
      defer_cleanup!
    ensure
      begin
        Containers.backend.delete_container(@container, force: true, **backend_deadline(@cleanup_deadline)) if @container
      rescue Docker::Error::DockerError
        nil
      rescue DeadlineExceeded
        defer_cleanup!
      else
        @container = nil
      end
    end

    def bounded_timeout(value)
      timeout = [ (value || @timeout).to_f, @timeout ].min
      @deadline ? [ timeout, @deadline - monotonic_now - CLEANUP_MARGIN ].min : timeout
    end

    def credential_expires_in
      return @timeout + CLEANUP_MARGIN unless @deadline

      [ @deadline - monotonic_now, 0 ].max
    end

    def deadline_expired?
      @deadline && @deadline <= monotonic_now
    end

    def backend_deadline(deadline = @deadline)
      return {} unless deadline

      { deadline: remaining_deadline(deadline) }
    end

    def command_backend_deadline(timeout)
      @deadline ? { deadline: timeout } : {}
    end

    def remaining_deadline(deadline = @deadline)
      remaining = deadline - monotonic_now
      raise DeadlineExceeded unless remaining.positive?

      remaining
    end

    def defer_cleanup!
      Rails.logger.warn(
        message: "containers.standalone_text_executor.cleanup_deferred",
        container_id: @container.id,
        account_id: account.id,
        runner_id: runner.id
      )
    end

    def defer_credential_harvest!(credential)
      Rails.logger.warn(
        message: "containers.standalone_text_executor.credential_harvest_deferred",
        runner_key: runner.runner_key, credential_id: credential.id, account_id: account.id
      )
    end

    def monotonic_now
      @clock.call(Process::CLOCK_MONOTONIC)
    end

    def container_config
      {
        "Image" => DEFAULTS[:image], "name" => "paid-text-#{account.id}-#{SecureRandom.hex(4)}",
        "User" => "agent", "WorkingDir" => "/home/agent",
        "HostConfig" => {
          "ReadonlyRootfs" => true, "CapDrop" => [ "ALL" ],
          "SecurityOpt" => [ "no-new-privileges:true" ],
          "Memory" => @memory_bytes, "MemorySwap" => @memory_bytes,
          "CpuPeriod" => 100_000, "CpuQuota" => DEFAULTS[:cpu_quota], "PidsLimit" => DEFAULTS[:pids_limit],
          "Tmpfs" => { "/tmp" => "exec,size=#{64 * 1024 * 1024},mode=1777", "/home/agent" => "size=#{256 * 1024 * 1024},mode=0700,uid=1000,gid=1000" },
          "NetworkMode" => NetworkPolicy::INFRA_NETWORK_NAME
        },
        "Env" => [ "HOME=/home/agent" ],
        "Labels" => {
          "paid.managed" => "true", "paid.resource" => "standalone_text_container",
          "paid.account_id" => account.id.to_s, "paid.runner_id" => runner.id.to_s,
          "paid.expires_at" => STANDALONE_TEXT_MAX_LIFETIME.from_now.iso8601
        },
        "Tty" => false, "OpenStdin" => false, "Cmd" => [ "tail", "-f", "/dev/null" ]
      }
    end
  end
end
