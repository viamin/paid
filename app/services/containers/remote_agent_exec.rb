# frozen_string_literal: true

module Containers
  # @spec CONTAINER-RUNTIME-095
  # A detached exec survives a lost TLS connection. Only the read-only
  # operations can be repeated once the launch has been requested.
  class RemoteAgentExec
    CHUNK_BYTES = 256 * 1024
    MAX_BYTES = 32 * 1024 * 1024
    OUTPUT_LIMIT_STATUS = 42
    STAGE_INPUT = <<~'PYTHON'.freeze
      import os, sys
      size = int(sys.argv[2])
      data = sys.stdin.buffer.read(size)
      if len(data) != size:
          sys.exit(1)
      fd = os.open(sys.argv[1] + ".in", os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
      with os.fdopen(fd, "wb") as stream:
          stream.write(data)
    PYTHON

    SUPERVISOR = <<~'PYTHON'.freeze
      import os, selectors, stat, struct, subprocess, sys
      prefix, limit = sys.argv[1], int(sys.argv[2])
      source = os.open(prefix + ".in", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
      os.unlink(prefix + ".in")
      if not stat.S_ISREG(os.fstat(source).st_mode):
          sys.exit(1)
      flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
      files = [os.open(prefix + suffix, flags, 0o600) for suffix in (".out", ".err")]
      child = subprocess.Popen(sys.argv[3:], stdin=source, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
      os.close(source)
      streams = selectors.DefaultSelector()
      streams.register(child.stdout, selectors.EVENT_READ, 1)
      streams.register(child.stderr, selectors.EVENT_READ, 2)
      sizes = [0, 0]
      while streams.get_map():
          for key, _ in streams.select():
              data = os.read(key.fd, 65536)
              if not data:
                  streams.unregister(key.fd)
                  continue
              sizes[key.data - 1] += len(data)
              if sum(sizes) <= limit and os.write(files[key.data - 1], data) != len(data):
                  raise OSError("short output copy")
      status = child.wait()
      for fd in files:
          os.close(fd)
      with os.fdopen(os.open(prefix + ".complete", flags, 0o600), "wb") as marker:
          marker.write(struct.pack(">QQ", *sizes) if sum(sizes) <= limit else b"limit")
      sys.exit(status if status >= 0 else 128 - status)
    PYTHON

    READ_OUTPUT = <<~PYTHON.freeze
      import os, stat, struct, sys
      prefix, limit, final = sys.argv[1], int(sys.argv[2]), sys.argv[3] == "1"
      flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
      if final:
          with os.fdopen(os.open(prefix + ".complete", flags), "rb") as marker:
              if not stat.S_ISREG(os.fstat(marker.fileno()).st_mode):
                  sys.exit(1)
              record = marker.read(17)
              if record == b"limit":
                  sys.exit(#{OUTPUT_LIMIT_STATUS})
              sizes = struct.unpack(">QQ", record)
      channels = []
      for index, suffix in enumerate((".out", ".err")):
          try:
              fd = os.open(prefix + suffix, flags)
          except FileNotFoundError:
              if not final and int(sys.argv[4 + index]) == 0:
                  channels.append(b"")
                  continue
              raise
          offset = int(sys.argv[4 + index])
          info = os.fstat(fd)
          if not stat.S_ISREG(info.st_mode) or info.st_size < offset:
              sys.exit(1)
          if final and info.st_size != sizes[index]:
              sys.exit(1)
          data = os.pread(fd, limit, offset)
          if len(data) != min(limit, info.st_size - offset):
              sys.exit(1)
          channels.append(data)
          os.close(fd)
      sys.stdout.buffer.write(struct.pack(">II", len(channels[0]), len(channels[1])))
      sys.stdout.buffer.write(channels[0])
      sys.stderr.buffer.write(channels[1])
    PYTHON

    def self.call(backend:, container:, command:, stdin:, wait:, deadline: nil, **options, &block)
      new(backend, container, [ wait, deadline ].compact.min, block).execute(command, stdin, options)
    end

    def initialize(backend, container, seconds, output)
      @backend = backend
      @container = container
      @deadline = now + seconds
      @output = output
      @prefix = "/tmp/paid-exec-#{SecureRandom.hex(16)}"
      @offsets = { stdout: 0, stderr: 0 }
      @messages = { stdout: [], stderr: [] }
      @pending = { stdout: "".b, stderr: "".b }
    end

    def execute(command, stdin, options)
      @operation = "upload_input"
      upload = [ "python3", "-c", STAGE_INPUT, @prefix, stdin.size.to_s ]
      _, _, status = DockerExecWithStdin.call(container: @container, command: upload, stdin:, wait: remaining, deadline: remaining)
      raise interruption(upload_exit_code: status) unless status == 0

      @operation = "launch"
      launch(command, options)
      collect
    rescue DockerExecWithStdin::InterruptedExec => error
      raise unless @operation == "upload_input"

      raise DockerExecWithStdin::InterruptedExec.new(**error.diagnostics, operation: @operation, error_class: "Errno::ECONNRESET")
    rescue Docker::Error::DockerError, Excon::Error, SystemCallError, IOError => error
      raise interruption(error_class: error_class(error)), cause: nil
    end

    private

    def launch(command, options)
      budget = [ 10, remaining ].min
      raise interruption(reason: "deadline") unless budget.positive?

      source = @container.connection
      connection = Docker::Connection.new(source.url, source.options.merge(
        timeout: budget, connect_timeout: budget, read_timeout: budget, write_timeout: budget, retry_limit: 0
      ))
      wrapped = [ "python3", "-c", SUPERVISOR, @prefix, MAX_BYTES.to_s, *command ]
      execution = Docker::Exec.create(options.merge("Container" => @container.id, "Cmd" => wrapped,
        "AttachStdin" => false, "AttachStdout" => false, "AttachStderr" => false, "Tty" => false), connection)
      @id = execution.id
      raise interruption(reason: "invalid_exec_id") unless @id.to_s.match?(/\A[a-zA-Z0-9_-]+\z/)
      raise interruption(reason: "deadline") unless remaining.positive?

      start_requested = true
      connection.post("/exec/#{@id}/start", nil, body: { "Detach" => true, "Tty" => false }.to_json,
        read_timeout: [ remaining, budget ].min)
    rescue Excon::Error::Socket, Docker::Error::TimeoutError => error
      raise unless start_requested

      # The daemon may already have accepted the start. Only inspect it.
      Rails.logger.warn(message: "remote_agent_exec.launch_unconfirmed", exec_id: @id, error_class: error_class(error))
    ensure
      cleanup(".in") unless start_requested
    end

    def collect
      loop do
        @state = inspect_state unless @state && !@state[:running]
        finished = !@state[:running]
        stdout, stderr = read_with_retry("read_output") { read_output(finished) }
        raise interruption(reason: "deadline") unless remaining.positive?

        deliver(:stdout, stdout) unless stdout.empty?
        deliver(:stderr, stderr) unless stderr.empty?
        next unless stdout.empty? && stderr.empty?

        if finished
          @pending.each { |channel, bytes| emit(channel, bytes) unless bytes.empty? }
          cleanup(".out", ".err", ".complete")
          return [ @messages[:stdout], @messages[:stderr], @state[:exit_code] ]
        end
        sleep [ 5, remaining ].min if remaining.positive?
      end
    end

    def inspect_state
      read_with_retry("inspect_exec") do
        state = DockerExecWithStdin.inspect_exec(@container.connection, @id, @deadline, strict: true)
        raise interruption(reason: "unknown_state") if state[:running].nil?
        raise interruption(reason: "missing_exit_code") if !state[:running] && !state[:exit_code].is_a?(Integer)

        state
      end
    end

    def read_with_retry(operation)
      @operation = operation
      @attempts = 0
      begin
        raise interruption(reason: "deadline") unless remaining.positive?

        @attempts += 1
        yield
      rescue Docker::Error::DockerError, Excon::Error, SystemCallError, IOError, JSON::ParserError => error
        failure = error.is_a?(DockerExecWithStdin::InterruptedExec) ? error : interruption(error_class: error_class(error))
        Rails.logger.warn(message: "remote_agent_exec.read_failed", **failure.diagnostics)
        raise failure, cause: nil if @attempts >= 3 || remaining <= 0
        raise failure, cause: nil if failure.diagnostics[:reason] == "output_limit"
        raise failure, cause: nil if error.is_a?(Docker::Error::UnauthorizedError) || error.is_a?(Excon::Error::Certificate)

        sleep [ @attempts, remaining ].min
        retry
      end
    end

    def error_class(error)
      underlying = error.is_a?(Excon::Error::Socket) ? error.socket_error : error
      underlying.class.name
    end

    def cleanup(*suffixes)
      budget = [ remaining, 3 ].min
      return unless budget.positive?

      paths = suffixes.map { |suffix| @prefix + suffix }
      _, _, status = @backend.exec_in_container(@container, [ "rm", "-f", "--", *paths ], deadline: budget, wait: budget)
      Rails.logger.warn(message: "remote_agent_exec.cleanup_deferred", exit_code: status) unless status == 0
    rescue Docker::Error::DockerError, Excon::Error, SystemCallError, IOError => error
      Rails.logger.warn(message: "remote_agent_exec.cleanup_deferred", error_class: error.class.name)
    end

    def interruption(**details)
      DockerExecWithStdin::InterruptedExec.new(exec_id: @id, running: @state&.fetch(:running),
        exit_code: @state&.fetch(:exit_code), operation: @operation, attempts: @attempts, **details)
    end

    def read_output(finished)
      budget = [ 10, remaining ].min
      command = [ "python3", "-c", READ_OUTPUT, @prefix, CHUNK_BYTES.to_s, finished ? "1" : "0",
        @offsets[:stdout].to_s, @offsets[:stderr].to_s ]
      output, errors, status = @backend.exec_in_container(@container, command, deadline: budget, wait: budget)
      if finished && status == OUTPUT_LIMIT_STATUS
        raise interruption(reason: "output_limit", reader_exit_code: status)
      end
      raise interruption(reader_exit_code: status) unless status == 0

      # A truncated Docker response can still have a successful reader exit.
      # Advance neither offset until the full pair has arrived.
      stdout = output.join.b
      stderr = errors.join.b
      lengths = stdout.unpack("N2")
      raise interruption(reason: "incomplete_packet") unless lengths == [ stdout.bytesize - 8, stderr.bytesize ]

      [ stdout.byteslice(8..), stderr ]
    end

    # Provision normalizes each chunk independently. Hold only an unfinished
    # UTF-8 suffix across reads, while tracking the exact raw Docker offset.
    UTF8_SUFFIX = /(?:[\xc2-\xdf]|[\xe0-\xef][\x80-\xbf]?|[\xf0-\xf4][\x80-\xbf]{0,2})\z/n

    def deliver(channel, bytes)
      @offsets[channel] += bytes.bytesize
      bytes = @pending[channel] + bytes unless @pending[channel].empty?
      suffix = bytes.byteslice([ bytes.bytesize - 4, 0 ].max, 4)[UTF8_SUFFIX]
      @pending[channel] = suffix || "".b
      bytes = bytes.byteslice(0, bytes.bytesize - suffix.bytesize) if suffix
      emit(channel, bytes) unless bytes.empty?
    end

    def emit(channel, bytes)
      @messages.fetch(channel) << bytes
      @output&.call(channel, bytes)
    end

    def remaining
      @deadline - now
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
