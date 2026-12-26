# frozen_string_literal: true

require "digest"
require "fileutils"
require "open3"
require_relative "dev_worker_supervisor"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-014
  class DevWorkerSigning
    Error = WorkerAdmission::AdmissionError
    FALLBACK = "tmp/local_secret.txt"
    # Resolve the same sources as Rails without calling secret_key_base, which
    # could create a fallback. Load the application without booting dotenv.
    PROBE = <<~RUBY
      require "./config/application"
      require "digest"
      file = Rails.root.join("tmp/local_secret.txt")
      key = unless ENV["SECRET_KEY_BASE_DUMMY"]
        ENV["SECRET_KEY_BASE"] || Rails.application.credentials.secret_key_base
      end
      key ||= File.binread(file) if File.file?(file)
      puts "paid_signing:" + (key.nil? ? "missing" : Digest::SHA256.hexdigest(key))
    RUBY

    def initialize(root, supervisor)
      @root = root
      @supervisor = supervisor
      @primary = File.join(root, FALLBACK)
    end

    def prepare(source, environment)
      align(environment)
      destination = File.join(source, FALLBACK)
      if primary_file?
        share_fallback(destination)
      elsif File.symlink?(destination)
        raise Error, "primary development signing file is unavailable"
      end

      digest = probe(@root, environment)
      raise Error, "primary development signing configuration is unavailable" if digest == "missing"
      unless probe(source, environment) == digest
        raise Error, "replacement development signing key differs from the primary"
      end
      digest
    end

    def verify(source, environment, expected)
      verify_link(source)
      primary = environment.dup
      align(primary)
      unless valid_digest?(expected) && probe(@root, primary) == expected && probe(source, environment) == expected
        raise Error, "development signing configuration changed before launch; preserve existing workers"
      end
    end

    def verify_recovery(source, environment, expected)
      align(environment)
      verify_startup(source, environment, expected)
    end

    def verify_startup(source, environment, expected)
      verify_link(source)
      primary = probe(@root, environment)
      expected ||= primary
      unless valid_digest?(expected) && primary == expected && probe(source, environment) == expected
        raise Error, "recorded development signing configuration changed"
      end
    end

    private

    def valid_digest?(value)
      value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
    end

    def align(environment)
      observed = @supervisor.signing_environment
      raise Error, "primary development signing environment is unavailable" unless observed
      raise Error, "primary development signing environment is blank" if observed["SECRET_KEY_BASE"]&.strip&.empty?

      DevWorkerSupervisor::SIGNING_VARIABLES.each { |name| environment.delete(name) }
      environment.merge!(observed)
    end

    def primary_file?
      if File.symlink?(@primary) || File.symlink?(File.dirname(@primary))
        raise Error, "primary development signing file is unsafe"
      end
      return false unless File.exist?(@primary)
      raise Error, "primary development signing file is unavailable or empty" unless File.file?(@primary) && File.size?(@primary)

      true
    end

    def share_fallback(destination)
      directory = File.dirname(destination)
      if File.symlink?(directory) || (File.exist?(directory) && !File.directory?(directory))
        raise Error, "replacement temporary directory is unsafe"
      end
      return if File.symlink?(destination) && File.readlink(destination) == @primary
      if File.exist?(destination) || File.symlink?(destination)
        raise Error, "replacement signing file already exists; inspect the recorded generation"
      end

      FileUtils.mkdir_p(directory, mode: 0o700)
      File.symlink(@primary, destination)
    end

    def verify_link(source)
      destination = File.join(source, FALLBACK)
      raise Error, "replacement temporary directory is unsafe" if File.symlink?(File.dirname(destination))
      return unless primary_file? || File.symlink?(destination)

      unless File.file?(@primary) && File.symlink?(destination) && File.readlink(destination) == @primary
        raise Error, "primary development signing file is unavailable or changed"
      end
    end

    def probe(workspace, environment)
      # A shell-only value must also be removed from the inherited subprocess environment.
      variables = DevWorkerSupervisor::SIGNING_VARIABLES.to_h { |name| [ name, nil ] }.merge(environment)
      output, status = Open3.capture2(variables, "timeout", "--kill-after=2s", "60s", "bundle", "exec", "ruby",
        "-e", PROBE, chdir: workspace, err: File::NULL)
      digest = output.lines.filter_map { |line| line.strip.delete_prefix("paid_signing:") if line.start_with?("paid_signing:") }
      return digest.first if status.success? && digest.one? && (valid_digest?(digest.first) || digest.first == "missing")

      raise Error, "development signing configuration is unavailable"
    rescue SystemCallError
      raise Error, "development signing configuration is unavailable"
    end
  end
end
