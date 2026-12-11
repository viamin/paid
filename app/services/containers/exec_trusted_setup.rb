# frozen_string_literal: true

module Containers
  # Only control-plane setup uses this boundary; agent commands use ordinary exec.
  class ExecTrustedSetup
    class ExecutionError < Docker::Error::DockerError
      attr_reader :stderr

      def initialize(message, stderr:)
        super(message)
        @stderr = stderr
      end
    end

    EXECUTABLES = { "sh" => "/bin/sh", "/bin/sh" => "/bin/sh",
      "chown" => "/usr/bin/chown", "/usr/bin/chown" => "/usr/bin/chown",
      "mkdir" => "/usr/bin/mkdir", "chmod" => "/usr/bin/chmod" }.freeze
    ENVIRONMENT = { "PATH" => "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
      "HOME" => "/root", "LANG" => "C.UTF-8" }.freeze

    # @spec CONTAINER-RUNTIME-060
    def self.call(container:, command:, backend:, timeout: 30)
      executable = EXECUTABLES[command.first] if command.is_a?(Array)
      raise ArgumentError, "Unsupported trusted setup executable" unless executable
      raise ArgumentError, "Invalid trusted setup timeout" unless timeout.is_a?(Numeric) && timeout.finite? && timeout.positive?

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      inspected = backend.get_container(container.id, deadline: timeout)
      configuration = inspected.info["Config"]
      unless configuration.is_a?(Hash) && configuration.key?("Env")
        raise Docker::Error::DockerError, "Trusted setup environment inspection unavailable"
      end

      environment = configuration["Env"]
      valid_entries = environment.is_a?(Array) && environment.all? { |entry| entry.is_a?(String) && entry.match?(/\A[^=\x00]+=/) }
      unless environment.nil? || valid_entries
        raise Docker::Error::DockerError, "Trusted setup environment inspection unavailable"
      end

      cleared = Array(environment).to_h { |entry| [ entry.split("=", 2).first, "" ] }
      env = cleared.merge(ENVIRONMENT).map { |key, value| "#{key}=#{value}" }
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise Docker::Error::TimeoutError, "Trusted setup deadline exhausted" unless remaining.positive?

      result = backend.exec_in_container(inspected, [ executable, *command.drop(1) ],
        user: "root", Privileged: true, Env: env, deadline: remaining, wait: remaining)
      unless result.is_a?(Array) && result[2].is_a?(Integer)
        raise Docker::Error::DockerError, "Trusted setup failed without an exit status"
      end
      unless result[2].zero?
        raise ExecutionError.new("Trusted setup exited with #{result[2]}", stderr: Array(result[1]).join)
      end

      result
    end
  end
end
