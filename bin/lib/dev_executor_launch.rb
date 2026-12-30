# frozen_string_literal: true

require "shellwords"
require_relative "dev_executor_preflight"
require_relative "dev_worker_generations"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016
  module DevExecutorLaunch
    Error = WorkerAdmission::AdmissionError
    ROLE_OVERRIDES = %w[WORKER_READINESS_FILE PAID_WORKER_STANDBY TEMPORAL_WORKER_MODE
                        TEMPORAL_PROMETHEUS_BIND_ADDRESS DEV_DETACHED PAID_MANAGED_WORKERS_STOPPED].freeze
    DATABASES = %w[PAID_DEVELOPMENT_DATABASE PAID_DEVELOPMENT_CABLE_DATABASE].freeze
    ROLES = %w[jobs web worker_agent worker_poll].freeze

    private

    def configure_target
      DevWorkerGenerations.private_directory(readiness)
      preflight.verify_shared_dependencies
      bindings = DevExecutorPreflight::CONFIGURATION.filter_map do |relative|
        source = File.join(@root, relative)
        next unless File.exist?(source)

        info = File.stat(source)
        if relative == "tmp/local_secret.txt" && (!info.file? || info.size.zero?)
          raise Error, "existing development signing material is unavailable"
        end
        bind_configuration(source, relative)
        [ relative, DevExecutorPreflight.configuration_identity(info) ]
      end
      @state["configuration"] = bindings.to_h
      @state["environment"] = target_environment(@environment)
      preflight.verify_signing unless @state["configuration"].key?("tmp/local_secret.txt")
      preflight.preflight(idle: false)
    end

    def bind_configuration(source, relative)
      destination = File.join(target, relative)
      parent = File.dirname(destination)
      until parent == target
        raise Error, "executor configuration crosses a temporary-directory link" if File.symlink?(parent)

        parent = File.dirname(parent)
      end
      if present?(destination)
        unless File.symlink?(destination) && File.realpath(destination) == File.realpath(source)
          raise Error, "executor operating configuration conflicts"
        end
      else
        FileUtils.mkdir_p(File.dirname(destination), mode: 0o700)
        File.symlink(File.realpath(source), destination)
      end
    end

    def target_environment(values)
      databases = DATABASES.to_h do |name|
        value = values[name]
        raise Error, "explicit operating database names are required" unless /\A[A-Za-z0-9_]{1,63}\z/.match?(value)

        [ name, value ]
      end
      socket = File.join(target, ".overmind.sock")
      databases.merge("PAID_EXECUTOR_REVISION" => @state.fetch("revision"), "TMPDIR" => readiness,
        "PAID_WORKER_SLOT_POOL_DIRECTORY" => pool, "PAID_DEV_UPDATE_WORKSPACE" => target,
        "PAID_DEV_UPDATE_OVERMIND_SOCKET" => socket, "OVERMIND_SOCKET" => socket, "SKIP_DEV_CLEANUP" => "1")
    end

    def launch_plan
      raise Error, "verified stopped ownership is required before bootstrap" unless %w[stopped launching].include?(phase)

      validate_bound(idle: true)
      verify_originals_gone
      raise Error, "target bootstrap is already present; inspect it instead of launching again" if @supervisor.runtime_present?(target)

      file = File.join(readiness, "Procfile")
      plan = { "cwd" => target, "argv" => [ "bin/dev", "--detach", "-f", file, "--root", target ],
               "environment" => @state.fetch("environment"), "unset" => @unset }
      if @state.key?("launch_plan") && @state["launch_plan"] != plan
        raise Error, "recorded executor launch plan changed"
      end
      content = launch_definition
      if present?(file)
        info = File.lstat(file)
        unless info.file? && info.uid == Process.uid && (info.mode & 0o077).zero? && matching_launch_definition?(file, content)
          raise Error, "executor launch definition changed"
        end
      else
        File.open(file, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |stream|
          stream.write(content)
          stream.flush
          stream.fsync
        end
      end
      @state["launch_plan"] = plan
      save("launching")
      plan
    end

    def matching_launch_definition?(file, content)
      return true if File.binread(file, content.bytesize + 1) == content

      # Protocol 1 may have written the file before the Ruby port. Compare
      # the exact rendering of the verified inputs, never parsed shell text.
      legacy = launch_definition { |value| legacy_shell_quote(value) }
      File.binread(file, legacy.bytesize + 1) == legacy
    end

    def legacy_shell_quote(value)
      return value if value.match?(%r{\A[a-zA-Z0-9_@%+=:,./-]+\z})

      "'#{value.gsub("'") { %q('"'"') }}'"
    end

    def launch_definition
      roles = []
      lines = File.readlines(File.join(target, "Procfile.dev"), chomp: true).map do |line|
        match = /\A(web|jobs|worker_poll|worker_agent): (.+)\z/.match(line)
        next line unless match

        name, command = match.captures
        roles << name
        values = @state.fetch("environment").dup
        if name == "jobs"
          values["WORKER_READINESS_FILE"] = File.join(readiness, "paid-worker-ready-jobs")
        elsif name.start_with?("worker_")
          values["WORKER_READINESS_FILE"] = worker_paths(readiness).fetch(name.delete_prefix("worker_"))
        end
        assignments = values.map do |key, value|
          quoted = block_given? ? yield(value) : Shellwords.escape(value)
          "#{key}=#{quoted}"
        end
        "#{name}: #{assignments.join(' ')} #{command}"
      end
      raise Error, "executor launch definition has missing or duplicate operating roles" unless roles.sort == ROLES

      lines.join("\n") + "\n"
    end
  end
end
