# frozen_string_literal: true

require "digest"
require "json"
require "rbconfig"
require_relative "../../../app/services/trusted_measurements"
require_relative "../../../app/services/trusted_measurements/deployment_signal"

module Paid
  module GoodJobWorker
    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
    class SourceAdoption
      class Unavailable < StandardError; end
      PREFLIGHT_TIMEOUT = 60
      PREFLIGHT_RETRY_INTERVAL = 60
      CLEAN_DIGEST = Digest::SHA256.hexdigest("")
      # Bundler sets BUNDLE_GEMFILE and BUNDLE_LOCKFILE for the parent checkout; an inherited
      # lockfile makes frozen boots resolve the target Gemfile against the parent's lockfile.
      BUNDLE_KEYS = %w[BUNDLE_BIN_PATH BUNDLE_GEMFILE BUNDLE_LOCKFILE BUNDLER_SETUP BUNDLER_VERSION RUBYLIB RUBYOPT RUBYGEMS_GEMDEPS].freeze

      attr_reader :error

      def initialize(workspace:, source:, capsule:, current:, preflight: nil, replace: nil)
        @workspace = File.realpath(workspace)
        @source = File.expand_path(source)
        @capsule = capsule
        @current = current
        @preflight = preflight || ->(target) { self.class.preflight(target, current:, workspace: @workspace) }
        @replace = replace || ->(target, expected) { self.class.replace_process(target, expected:, workspace: @workspace) }
        @draining = false
      end

      def draining?
        @draining
      end

      def poll
        @error = nil
        return finish_drain if draining?

        target = target_source
        return :serving unless target && target.fetch("source") != @source
        if target == @failed_target && Process.clock_gettime(Process::CLOCK_MONOTONIC) < @retry_after
          @error = @failed_error
          return :unavailable
        end
        raise Unavailable, "target preflight differs from current database or limits" unless @preflight.call(target) == @current

        @target = target
        @draining = true
        @capsule.shutdown(timeout: nil)
        :draining
      rescue StandardError => error
        @error = error.is_a?(Unavailable) ? error.message : error.class.name
        if target && !draining?
          @failed_target = target
          @failed_error = @error
          @retry_after = Process.clock_gettime(Process::CLOCK_MONOTONIC) + PREFLIGHT_RETRY_INTERVAL
        end
        :unavailable
      end

      def self.execution_receipt(max_threads:, queues:)
        database = ActiveRecord::Base.connection_pool.with_connection do |connection|
          connection.select_one("SELECT current_database() AS database, inet_server_addr() AS address, " \
            "inet_server_port() AS port, pg_postmaster_start_time() AS started_at")
        end
        cable = ActiveRecord::Base.configurations.configs_for(env_name: Rails.env, name: "cable")
        cable_config = cable&.configuration_hash&.slice(:adapter, :host, :port, :database) || {}
        {
          "database" => Digest::SHA256.hexdigest(JSON.generate([ database, cable_config ])),
          "database_name" => ActiveRecord::Base.connection_db_config.database,
          "cable_database_name" => cable_config[:database],
          "max_threads" => max_threads, "queues" => queues,
          "execution_mode" => GoodJob.configuration.execution_mode.to_s,
          "cron" => GoodJob.configuration.enable_cron?
        }
      end

      def self.identity(source)
        TrustedMeasurements::DeploymentSignal.current(root: source, environment: "development")
      end

      def self.readiness(source:, identity:, receipt:)
        {
          protocol: 1, source: File.realpath(source), deployment_revision: identity,
          process_start: File.read("/proc/self/stat").split(") ", 2).last.split.fetch(19),
          boot_id: File.read("/proc/sys/kernel/random/boot_id").strip,
          receipt_digest: Digest::SHA256.hexdigest(JSON.generate(receipt))
        }
      end

      def self.environment(target, expected:, workspace:)
        cleared = ENV.keys.grep(/\AGIT_/).concat(BUNDLE_KEYS).to_h { |key| [ key, nil ] }
        cleared.merge("RAILS_ENV" => "development", "BUNDLE_GEMFILE" => File.join(target.fetch("source"), "Gemfile"),
          "PAID_DEV_UPDATE_WORKSPACE" => workspace,
          "PAID_DEVELOPMENT_DATABASE" => expected.fetch("database_name"),
          "PAID_DEVELOPMENT_CABLE_DATABASE" => expected.fetch("cable_database_name"),
          "PAID_GOOD_JOB_ADOPTION_EXPECTED" => JSON.generate(expected),
          "PAID_GOOD_JOB_ADOPTION_REVISION" => target.fetch("revision"))
      end

      def self.preflight(target, current:, workspace:)
        source = target.fetch("source")
        pid = Process.spawn(environment(target, expected: current, workspace:).merge("GOOD_JOB_BOOTSTRAP_ON_START" => "false"), RbConfig.ruby,
          File.join(source, "bin/jobs"), "--adoption-preflight", chdir: source,
          pgroup: true, close_others: true, out: File::NULL, err: $stderr)
        completed = nil
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + PREFLIGHT_TIMEOUT
        loop do
          completed, status = Process.waitpid2(pid, Process::WNOHANG)
          if completed
            raise Unavailable, "target preflight did not pass" unless status.success?

            return current
          end
          raise Unavailable, "target preflight timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

          sleep 0.05
        end
      ensure
        if pid && !completed
          begin
            Process.kill("KILL", -pid)
            Process.waitpid(pid)
          rescue Errno::ESRCH, Errno::ECHILD
            nil
          end
        end
      end

      def self.replace_process(target, expected:, workspace:)
        source = target.fetch("source")
        Kernel.exec(environment(target, expected:, workspace:), RbConfig.ruby,
          File.join(source, "bin/jobs"), chdir: source, close_others: true)
      end

      private

      def finish_drain
        return :draining unless @capsule.shutdown?

        @capsule.shutdown(timeout: -1)
        validate_source!(@target)
        @replace.call(@target, @current)
        :replaced
      end

      def target_source
        path = File.join(@workspace, "tmp/dev-worker-generations/current.json")
        return unless File.exist?(path) || File.symlink?(path)

        state = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
          info = file.stat
          raise Unavailable, "generation journal is not private and bounded" unless info.file? && info.uid == Process.uid &&
            (info.mode & 0o077).zero? && info.size <= 65_536

          JSON.parse(file.read(65_537))
        end
        raise Unavailable, "generation journal must be an object" unless state.is_a?(Hash)
        return unless %w[adopted active].include?(state["phase"])
        raise Unavailable, "invalid generation identity" unless state["generation"].to_s.match?(/\A[0-9a-f]{32}\z/) &&
          state["target"].to_s.match?(/\A[0-9a-f]{40}\z/)

        source = File.join(@workspace, "tmp/dev-worker-generations", state.fetch("generation"), "source")
        raise Unavailable, "generation source path differs" unless state["source"] == source

        target = { "source" => source, "revision" => state.fetch("target") }
        validate_source!(target)
        target
      end

      def validate_source!(target)
        source = target.fetch("source")
        raise Unavailable, "generation source is redirected" unless File.realpath(source) == source
        raise Unavailable, "target lacks GoodJob adoption protocol" unless File.file?(File.join(source, "lib/paid/good_job_worker/source_adoption.rb"))
        expected = "development:#{target.fetch('revision')}:#{CLEAN_DIGEST}"
        raise Unavailable, "generation source changed" unless self.class.identity(source) == expected
      end
    end
  end
end
