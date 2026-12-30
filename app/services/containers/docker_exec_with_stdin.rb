# frozen_string_literal: true

require "docker-api"

module Containers
  # docker-api's exec stdin path omits the HTTP upgrade headers. Docker can
  # return before the command completes, leaving its exit status unavailable.
  # Input must be framed or interactive; EOF-driven commands cannot use this transport.
  # @spec LLM-ROUTING-006 LLM-ROUTING-013
  class DockerExecWithStdin
    class InterruptedExec < Excon::Error::Socket
      attr_reader :diagnostics

      def initialize(**diagnostics)
        @diagnostics = diagnostics
        super("Docker exec result could not be confirmed")
      end
    end

    def self.call(container:, command:, stdin:, wait:, deadline: nil, tty: false, **options, &block)
      absolute_deadline = deadline && monotonic_now + deadline
      execution = with_deadline(container, absolute_deadline) do
        Docker::Exec.create(exec_config(container, command, options.merge("Tty" => tty)), container.connection)
      end
      messages = Docker::Messages.new
      last_output = nil
      with_deadline(container, absolute_deadline) do |remaining|
        stream = stream_input(stdin, messages, deadline: absolute_deadline, tty: tty, &block)
        container.connection.post("/exec/#{execution.id}/start", nil,
          body: { Tty: tty, Detach: false }.to_json,
          headers: { "Connection" => "Upgrade", "Upgrade" => "tcp" },
          expects: [ 101 ], read_timeout: [ wait, remaining ].compact.min,
          hijack_block: ->(socket) { stream.call(socket, -> { last_output = monotonic_now }) })
      end
      exit_code = with_deadline(container, absolute_deadline) { execution.json["ExitCode"] }
      [ messages.stdout_messages, messages.stderr_messages, exit_code ]
    rescue Excon::Error::Socket => e
      raise e.cause if e.cause.is_a?(Docker::Error::TimeoutError)
      raise unless execution && (e.socket_error.is_a?(Errno::ECONNRESET) || e.cause.is_a?(Errno::ECONNRESET))

      silence = (monotonic_now - last_output).round(3) if last_output
      state = inspect_exec(container.connection, execution.id, absolute_deadline)
      raise InterruptedExec.new(exec_id: execution.id, seconds_since_output: silence, **state)
    end

    # @spec CONTAINER-RUNTIME-096
    def self.inspect_exec(connection, id, deadline, strict: false)
      unknown = { running: nil, exit_code: nil }
      budget = deadline ? [ 3, deadline - monotonic_now ].min : 3
      return unknown unless budget.positive? && id.to_s.match?(/\A[a-zA-Z0-9_-]+\z/)

      fresh = Docker::Connection.new(connection.url, connection.options.merge(
        timeout: budget, connect_timeout: budget, read_timeout: budget, write_timeout: budget, retry_limit: 0
      ))
      state = JSON.parse(fresh.get("/exec/#{id}/json"))
      return unknown unless state.is_a?(Hash) && [ true, false ].include?(state["Running"])

      { running: state["Running"], exit_code: state["ExitCode"].is_a?(Integer) ? state["ExitCode"] : nil }
    rescue Docker::Error::DockerError, Excon::Error, SystemCallError, IOError, JSON::ParserError
      raise if strict

      unknown
    end

    def self.exec_config(container, command, options)
      {
        "Container" => container.id,
        "Cmd" => command,
        "AttachStdin" => true,
        "AttachStdout" => true,
        "AttachStderr" => true,
        "Tty" => false
      }.merge(options)
    end
    private_class_method :exec_config

    def self.with_deadline(container, absolute_deadline)
      return yield unless absolute_deadline

      remaining = absolute_deadline - monotonic_now
      raise Docker::Error::TimeoutError, "Docker operation deadline expired" unless remaining.positive?

      original_connection = container.connection
      container.connection = deadline_connection(original_connection, absolute_deadline)
      yield remaining
    ensure
      container.connection = original_connection if original_connection
    end
    private_class_method :with_deadline

    def self.deadline_connection(connection, absolute_deadline)
      DeadlineConnection.new(connection, absolute_deadline)
    end
    private_class_method :deadline_connection

    class DeadlineConnection < Docker::Connection
      def initialize(connection, absolute_deadline)
        super(connection.url, connection.options)
        @absolute_deadline = absolute_deadline
      end

      def request(*args, &block)
        remaining = @absolute_deadline - Containers::DockerExecWithStdin.send(:monotonic_now)
        raise Docker::Error::TimeoutError, "Docker operation deadline expired" unless remaining.positive?

        Docker::Connection.new(url, options.merge(timeout: remaining, retry_limit: 0)).request(*args, &block)
      end
    end

    def self.monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
    private_class_method :monotonic_now

    def self.stream_input(stdin, messages, deadline: nil, tty: false, &block)
      attach = Docker::Util.attach_for(block, messages, tty)
      lambda do |socket, on_output|
        # The materializer reads a declared byte count. Half-closing this
        # socket makes Docker end the attached stream before a quiet command
        # finishes, so leave the write side open until Docker closes it.
        writer = Thread.new { copy_input(stdin, socket) }
        begin
          loop do
            chunk = read_stream(socket, deadline)
            on_output.call
            attach.call(chunk, nil, nil)
          end
        rescue EOFError
          nil
        ensure
          socket.close if deadline_expired?(deadline)
          writer.kill if writer.alive?
          writer.join
          writer.value
        end
      end
    end
    private_class_method :stream_input

    def self.read_stream(socket, deadline)
      return socket.readpartial(512) unless deadline

      remaining = deadline - monotonic_now
      raise Docker::Error::TimeoutError, "Docker operation deadline expired" unless remaining.positive?

      raise Docker::Error::TimeoutError, "Docker operation deadline expired" unless IO.select([ socket ], nil, nil, remaining)

      socket.read_nonblock(512)
    rescue IO::WaitReadable
      retry
    end
    private_class_method :read_stream

    def self.deadline_expired?(deadline)
      deadline && monotonic_now >= deadline
    end
    private_class_method :deadline_expired?

    def self.copy_input(stdin, socket)
      IO.copy_stream(stdin, socket)
    rescue Errno::EPIPE, Errno::ECONNRESET, IOError
      # A command may exit without consuming its complete input. Docker closes
      # the write side in that case, but the completed exec status remains the
      # authoritative result.
      nil
    end
    private_class_method :copy_input
  end
end
