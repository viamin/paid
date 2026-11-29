# frozen_string_literal: true

require "base64"
require "shellwords"
require "timeout"

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-057
  class Build
    # The supervisor's lifetime bounds work even if the API client disappears.
    SETUP = <<~SH.freeze
      set -eu
      apt-get update -qq
      apt-get install -y --no-install-recommends libclang-dev unzip
      install -d -o 1001 -g 1001 /workspace/review-build /tmp/bundle /tmp/bundle-config
    SH
    RECIPE = <<~SH.freeze
      set -eu
      cd /workspace/review-build
      git init -q
      git remote add origin https://github.com/viamin/paid.git
      git -c credential.helper= fetch --depth 1 origin "$SOURCE_REVISION"
      git checkout --detach FETCH_HEAD
      test "$(git rev-parse HEAD)" = "$SOURCE_REVISION"
      ruby -e "$INPUT_VERIFIER"
      if [ -f bin/install-temporal-build-tools ]; then bin/install-temporal-build-tools; fi
      export CARGO_HOME="$HOME/.local/share/paid-temporal-build/cargo"
      export RUSTUP_HOME="$HOME/.local/share/paid-temporal-build/rustup"
      export PROTOC="$HOME/.local/share/paid-temporal-build/protoc/bin/protoc"
      export PROTOC_INCLUDE="$HOME/.local/share/paid-temporal-build/protoc/include"
      export PATH="$CARGO_HOME/bin:$HOME/.local/share/paid-temporal-build/protoc/bin:$PATH"
      bundle install --jobs 1 --retry 0
      bundle check
    SH

    def self.recipe_digest
      Digest::SHA256.hexdigest(File.read(__FILE__) + File.read(Rails.root.join("app/services/review_dependency_images/manifest.rb")) + JSON.generate(ReviewDependencyBuild::LIMITS))
    end

    def self.verifier(manifest)
      source = Base64.strict_encode64(File.read(Rails.root.join("app/services/review_dependency_images/manifest.rb")))
      data = Base64.strict_encode64(JSON.generate(manifest))
      "require 'base64'; eval(Base64.strict_decode64('#{source}')); ReviewDependencyImages::Manifest.new(JSON.parse(Base64.strict_decode64('#{data}'))).verify_checkout!(Dir.pwd)"
    end

    def self.call(build:, backend: Containers.backend)
      new(build, backend).call
    end

    def initialize(build, backend)
      @build = build
      @backend = backend
    end

    def call
      claimed = false
      begin
        @build.with_lock do
          return @build unless @build.status == "queued"

          @build.update!(status: "running", started_at: Time.current,
            receipt: @build.receipt.merge("ownership_token" => @build.receipt["ownership_token"].presence || SecureRandom.hex(16), "network_intent" => "explicit_internet"))
          claimed = true
        end
        @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ReviewDependencyBuild::TIMEOUT_SECONDS
        raise ArgumentError, "Build backend changed" unless @backend.is_a?(Containers::Backends::LocalDocker) && @backend.identifier == @build.container_host
        raise ArgumentError, "Recipe changed; this attempt cannot run" unless @build.manifest.fetch("recipe") == self.class.recipe_digest
        raise Pundit::NotAuthorizedError unless ProjectPolicy.new(@build.user, @build.project).update?
        raise ArgumentError, "Pilot disabled" unless FeatureFlags.enabled?(:prepared_review_dependencies, project: @build.project)

        Prepare.ensure_capacity!(project: @build.project, user: @build.user, backend: @backend, already_admitted: true)
        @network = NetworkPolicy.contract_for_policy(ExecutionRunners::NetworkingPolicy.explicit_internet)
        NetworkPolicy.ensure_network!(network: @network.network, backend: @backend, deadline: remaining)
        name = "paid-review-dependencies-#{@build.id}-#{@build.receipt.fetch('ownership_token')[0, 12]}"
        @build.update!(receipt: @build.receipt.merge("container_name" => name, "attempt_consumed" => true))
        @creation_requested = true
        @container = @backend.create_container(container_config.merge("name" => name), deadline: remaining)
        @build.update!(container_id: @container.id)
        @backend.start_container(@container, deadline: remaining)
        monitor_storage
        execute!(SETUP, user: "0", phase: "native_tools", env: [ "DEBIAN_FRONTEND=noninteractive" ])
        execute!(RECIPE, user: "1001:1001", phase: "dependencies", env: [ "SOURCE_REVISION=#{@build.source_revision}", "INPUT_VERIFIER=#{self.class.verifier(@build.manifest)}", "BUNDLE_PATH=/tmp/bundle", "BUNDLE_APP_CONFIG=/tmp/bundle-config", "BUNDLE_FROZEN=true", "CARGO_BUILD_JOBS=1", "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_TERMINAL_PROMPT=0" ])
        raise ArgumentError, @storage_failure if @storage_failure

        # No review credentials were ever materialized in this container.
        @image = @backend.commit_container(@container, deadline: remaining, changes: [ "USER agent", "WORKDIR /workspace", "CMD [\"/bin/bash\"]" ])
        @build.update!(receipt: @build.receipt.merge("local_image_id" => @image.id, "build_exit_code" => 0))
      rescue StandardError => error
        @error = error
        @deferred = error.is_a?(Prepare::DeferredError) && !@creation_requested
      ensure
        if claimed
          @error ||= $!
          stop_monitor
          cleanup
          receipt = @build.receipt.merge("cleanup_verified" => @cleanup_verified == true,
            "error_class" => @error&.class&.name, "error_message" => (@error && AgentRun::ErrorMessageSanitizer.call(text: @error.message)), "failure" => (@deferred ? "capacity_deferred_before_execution" : (@error ? "preparation_failed" : nil)),
            "attempt_consumed" => !@deferred)
          if @deferred
            receipt["deferrals"] = (Array(receipt["deferrals"]) + [ { "at" => Time.current.utc.iso8601, "reason" => receipt["error_message"] } ]).last(10)
          end
          status = @deferred ? "deferred" : (@error || !@cleanup_verified || !@image ? "failed" : "succeeded")
          @build.update!(status: status, completed_at: Time.current, receipt: receipt)
        end
      end
      @build
    end

    private

    def container_config
      { "Image" => @build.base_image, "Cmd" => [ "ruby", "-e", "sleep [Float(ARGV.fetch(0)) - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max", @deadline.to_s ],
       "User" => "0", "Env" => [ "HOME=/home/agent" ],
       "Labels" => { "dev.paid.review-dependency-build" => @build.id.to_s, "dev.paid.review-dependency-owner" => @build.receipt.fetch("ownership_token") },
       "HostConfig" => { "NetworkMode" => @network.network, "Memory" => ReviewDependencyBuild::MEMORY_BYTES, "CpuPeriod" => 100_000, "CpuQuota" => 100_000,
                        "PidsLimit" => 128, "SecurityOpt" => [ "no-new-privileges:true" ], "CapDrop" => [ "ALL" ], "CapAdd" => %w[CHOWN DAC_OVERRIDE FOWNER SETUID SETGID] } }
    end

    def execute!(script, user:, phase:, env: [])
      deadline = remaining
      out, err, code = @backend.exec_in_container(@container, [ "/bin/bash", "-c", script ], user: user, "Env" => env, wait: deadline, deadline: deadline)
      text = Array(out).join + Array(err).join
      phases = Array(@build.receipt["phases"]) + [ { "phase" => phase, "exit_code" => code,
        "output_sha256" => Digest::SHA256.hexdigest(text), "output_tail" => sanitized_tail(text) } ]
      @build.update!(receipt: @build.receipt.merge("last_exit_code" => code, "phases" => phases))
      raise ArgumentError, "Dependency preparation exited #{code.inspect}" unless code == 0

      out
    end

    def sanitized_tail(text)
      normalized = AgentRun::ErrorMessageSanitizer.normalize_encoding(text)
      cleaned = Knowledge::Redaction::Redactor.call(text: normalized).clean_text
      AgentRun::ErrorMessageSanitizer.redact_secrets(cleaned).last(500)
    end

    def remaining
      seconds = @deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise Timeout::Error, "Preparation deadline exhausted" unless seconds.positive?

      seconds
    end

    def monitor_storage
      @monitor_mutex = Mutex.new
      @monitor_condition = ConditionVariable.new
      @monitor = Thread.new do
        loop do
          break if @monitor_mutex.synchronize { @monitor_condition.wait(@monitor_mutex, 2); @stop_monitor }

          ActiveRecord::Base.connection_pool.with_connection do
            Prepare.ensure_controls!(project: @build.project, backend: @backend)
          end
          observation = @backend.backing_storage_observation
          unless observation[:available_bytes].is_a?(Numeric) && observation[:available_bytes] > 5.gigabytes && observation[:scope] && observation[:observed_at] && observation[:observed_at] >= 30.seconds.ago
            @storage_failure = "Backing storage reserve unavailable"
            @backend.delete_container(@container, force: true, deadline: 5)
            break
          end
        end
      rescue StandardError
        @storage_failure = "Preparation monitoring failed or execution was disabled"
        @backend.delete_container(@container, force: true, deadline: 5)
      end
      @monitor.report_on_exception = false
    end

    def stop_monitor
      return unless @monitor

      @monitor_mutex.synchronize { @stop_monitor = true; @monitor_condition.signal }
      @monitor.join(10)
      @error ||= Timeout::Error.new("Storage monitor did not terminate") if @monitor.alive?
      @error ||= ArgumentError.new(@storage_failure) if @storage_failure
    end

    def cleanup
      return @cleanup_verified = !@creation_requested unless @container

      @backend.delete_container(@container, force: true, deadline: 10)
      @backend.get_container(@container.id)
      @cleanup_verified = false
    rescue Docker::Error::NotFoundError
      @cleanup_verified = true
    rescue StandardError => error
      @error ||= error
      @cleanup_verified = false
    end
  end
end
