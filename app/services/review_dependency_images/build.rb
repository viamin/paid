# frozen_string_literal: true

require "base64"
require "timeout"

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-065 CONTAINER-RUNTIME-076
  class Build
    MAX_OUTPUT_BYTES = 2.megabytes
    MONITOR_INTERVAL_SECONDS = 2
    SUPERVISOR = "sleep [Float(ARGV.fetch(0)) - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max"
    class OutputLimitError < StandardError; end

    # The supervisor's lifetime bounds work even if the API client disappears.
    SETUP = <<~SH.freeze
      set -eu
      apt-get update -qq
      apt-get install -y --no-install-recommends libclang-dev unzip iptables
      install -d -o 1001 -g 1001 /workspace/review-build /workspace/review-native-check /workspace/review-native-tmp #{Manifest::BUNDLE_PATH} /tmp/bundle-config
    SH
    NETWORK_SETUP = <<~SH.freeze
      set -eu
      test "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6)" = 1
      iptables -P OUTPUT DROP
      iptables -F OUTPUT
      iptables -A OUTPUT -o lo -j ACCEPT
      iptables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
      for range in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4; do
        iptables -A OUTPUT -d "$range" -j DROP
      done
      iptables -A OUTPUT -p tcp -m multiport --dports 80,443 -j ACCEPT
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
      git worktree add --detach /workspace/review-native-check "$SOURCE_REVISION"
      cd /workspace/review-native-check
      ruby -e "$INPUT_VERIFIER"
      export LANG=C.UTF-8 LC_ALL=C.UTF-8 TMPDIR=/workspace/review-native-tmp
      printf '#!/bin/sh\\nexit 0\\n' > "$TMPDIR/executable-probe"
      chmod 700 "$TMPDIR/executable-probe"
      "$TMPDIR/executable-probe"
      rm "$TMPDIR/executable-probe"
      bundle exec ruby -rtemporalio/worker -rjson -rdigest -rtmpdir -e '
        abort "Nonroot UTF-8 runtime required" unless Process.uid == 1001 && Encoding.default_external == Encoding::UTF_8
        paths = File.readlines("/proc/self/maps").filter_map { |line| line.split.last if line.include?("temporalio_bridge") }.uniq
        abort "Native bridge not loaded" if paths.empty?
        puts JSON.generate(uid: Process.uid, tmpdir: Dir.tmpdir,
          native_bridges: paths.to_h { |path| [path, Digest::SHA256.file(path).hexdigest] })
      '
      RAILS_ENV="test" bundle exec rspec spec/lib/paid/worker_admission_native_spec.rb spec/lib/paid/temporal_worker_dependency_boot_spec.rb --format progress
      cd /workspace/review-build
      git worktree remove --force /workspace/review-native-check
    SH

    def self.recipe_digest
      Digest::SHA256.hexdigest(File.read(__FILE__) + File.read(Rails.root.join("app/services/review_dependency_images/manifest.rb")) + JSON.generate(ReviewDependencyBuild::LIMITS))
    end

    def self.verifier(manifest)
      source = Base64.strict_encode64(File.read(Rails.root.join("app/services/review_dependency_images/manifest.rb")))
      data = Base64.strict_encode64(JSON.generate(manifest))
      "require 'base64'; eval(Base64.strict_decode64('#{source}')); ReviewDependencyImages::Manifest.new(JSON.parse(Base64.strict_decode64('#{data}'))).verify_checkout!(Dir.pwd)"
    end

    def self.call(build:, backend: Containers.backend, execution_permit: nil)
      new(build, backend, execution_permit: execution_permit).call
    end

    def self.host_config(network:)
      { "NetworkMode" => network, "Memory" => ReviewDependencyBuild::MEMORY_BYTES,
       "CpuPeriod" => 100_000, "CpuQuota" => 100_000, "PidsLimit" => 128,
       "SecurityOpt" => [ "no-new-privileges:true" ], "CapDrop" => [ "ALL" ],
       "CapAdd" => %w[CHOWN DAC_OVERRIDE FOWNER SETUID SETGID NET_ADMIN],
       "Sysctls" => { "net.ipv6.conf.all.disable_ipv6" => "1" } }
    end

    def initialize(build, backend, execution_permit: nil)
      @build = build
      @backend = backend
      @execution_permit = execution_permit
      @account = build.account
    end

    def call
      if @execution_permit.nil? && @build.execution_reservations.exists?
        raise ArgumentError, "Scheduler-owned images require an execution permit"
      end
      claimed = false
      begin
        if @execution_permit
          claimed = @execution_permit.claim!(@build, @backend)
          return @build unless claimed
        else
          @build.with_lock do
            return @build unless @build.status == "queued"

            @build.update!(status: "running", started_at: Time.current,
              receipt: @build.receipt.merge("ownership_token" => @build.receipt["ownership_token"].presence || SecureRandom.hex(16), "network_intent" => "explicit_internet"))
            claimed = true
          end
        end
        @deadline = @execution_permit ? @execution_permit.deadline : Process.clock_gettime(Process::CLOCK_MONOTONIC) + ReviewDependencyBuild::TIMEOUT_SECONDS
        raise ArgumentError, "Build backend changed" unless @backend.is_a?(Containers::Backends::LocalDocker) && @backend.identifier == @build.container_host
        raise ArgumentError, "Recipe changed; this attempt cannot run" unless @build.manifest.fetch("recipe") == self.class.recipe_digest
        raise Pundit::NotAuthorizedError unless ProjectPolicy.new(@build.user, @build.project).update?
        unless @execution_permit || FeatureFlags.enabled?(:prepared_review_dependency_builds, project: @build.project)
          raise ArgumentError, "Preparation disabled"
        end

        unless @execution_permit
          Prepare.ensure_capacity!(project: @build.project, user: @build.user, backend: @backend,
            already_admitted: true)
        end
        @execution_permit&.verify!(@build, @backend)
        @network = NetworkPolicy.contract_for_policy(ExecutionRunners::NetworkingPolicy.explicit_internet)
        NetworkPolicy.ensure_network!(network: @network.network, backend: @backend, deadline: remaining)
        name = "paid-review-dependencies-#{@build.id}-#{@build.receipt.fetch('ownership_token')[0, 12]}"
        @build.update!(receipt: @build.receipt.merge("container_name" => name, "attempt_consumed" => true))
        @execution_permit&.verify!(@build, @backend)
        @creation_requested = true
        permit_options = @execution_permit ? { execution_permit: @execution_permit } : {}
        @container = @backend.create_container(container_config.merge("name" => name), deadline: remaining, **permit_options)
        @build.update!(container_id: @container.id)
        @execution_permit&.verify!(@build, @backend)
        @backend.start_container(@container, deadline: remaining, **permit_options)
        monitor_storage
        execute!(SETUP, user: "0", phase: "native_tools", env: [ "DEBIAN_FRONTEND=noninteractive" ])
        execute!(NETWORK_SETUP, user: "0", phase: "network_isolation")
        @build.update!(receipt: @build.receipt.merge("network_enforcement" => "public_http_https_only"))
        execute!(RECIPE, user: "1001:1001", phase: "dependencies", env: [ "SOURCE_REVISION=#{@build.source_revision}", "INPUT_VERIFIER=#{self.class.verifier(@build.manifest)}", "BUNDLE_PATH=#{Manifest::BUNDLE_PATH}", "BUNDLE_APP_CONFIG=/tmp/bundle-config", "BUNDLE_FROZEN=true", "CARGO_BUILD_JOBS=1", "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_TERMINAL_PROMPT=0" ])
        raise ArgumentError, @storage_failure if @storage_failure

        # No review credentials were ever materialized in this container.
        @image = commit_container
        @execution_permit&.verify!(@build, @backend)
        @build.with_lock do
          @build.update!(receipt: @build.receipt.merge("local_image_id" => @image.id, "build_exit_code" => 0))
        end
      rescue StandardError => error
        @error = error
        @deferred = error.is_a?(Prepare::DeferredError) && !@creation_requested
      ensure
        if claimed
          @error ||= $!
          stop_monitor
          cleanup
          if @execution_permit
            @execution_permit.settle!(@build) { |owner| persist_result(owner) }
          else
            @build.with_lock { persist_result }
          end
        end
      end
      @build
    end

    private

    def persist_result(owner = nil)
      return if owner && @build.current_execution_reservation&.id != owner.id

      lost_authority = owner && owner.state != "running"
      @error ||= ArgumentError.new("Image execution ownership changed before completion") if lost_authority
      cancelled = owner && (owner.state == "cancelled" || owner.defer_reason == "operator_cancelled")
      failure = cancelled ? "operator_cancelled" : (@deferred ? "capacity_deferred_before_execution" : (@error ? "preparation_failed" : nil))
      receipt = @build.receipt.merge("cleanup_verified" => @cleanup_verified == true,
        "error_class" => @error&.class&.name,
        "error_message" => (@error && AgentRun::ErrorMessageSanitizer.call(text: @error.message)),
        "failure" => failure, "attempt_consumed" => !@deferred)
      if lost_authority && @image
        receipt.except!("local_image_id", "build_exit_code")
        receipt["unaccepted_image_id"] = @image.id
      end
      receipt.merge!(error_receipt("monitor_error", @monitor_error))
      receipt.merge!(error_receipt("monitor_cleanup_error", @monitor_cleanup_error))
      receipt.merge!(error_receipt("cleanup_error", @cleanup_error))
      receipt["monitor_stop"] = @monitor_stop if @monitor_stop
      receipt["response_failed_at"] = @response_failed_at.utc.iso8601(6) if @response_failed_at
      if @deferred
        receipt["deferrals"] = (Array(receipt["deferrals"]) + [ { "at" => Time.current.utc.iso8601, "reason" => receipt["error_message"] } ]).last(10)
      end
      status = @deferred ? "deferred" : (@error || !@cleanup_verified || !@image ? "failed" : "succeeded")
      @build.update!(status: status, completed_at: (owner&.terminal? && @build.completed_at) || Time.current, receipt: receipt)
    end

    def commit_container
      @execution_permit&.verify!(@build, @backend)
      @backend.commit_container(@container, deadline: remaining, changes: [ "USER agent", "WORKDIR /workspace", "CMD [\"/bin/bash\"]" ])
    rescue Docker::Error::TimeoutError
      @response_failed_at = Time.current
      raise
    end

    def container_config
      { "Image" => @build.base_image, "Cmd" => [ "ruby", "-e", SUPERVISOR, @deadline.to_s ],
       "User" => "0", "Env" => [ "HOME=/home/agent" ],
       "Labels" => { "dev.paid.review-dependency-build" => @build.id.to_s, "dev.paid.review-dependency-owner" => @build.receipt.fetch("ownership_token") },
       "HostConfig" => self.class.host_config(network: @network.network) }
    end

    def execute!(script, user:, phase:, env: [])
      @execution_permit&.verify!(@build, @backend)
      text = +"".b
      digest = Digest::SHA256.new
      bytes = 0
      complete = false
      code = nil
      begin
        deadline = remaining
        _, _, code = @backend.exec_in_container(@container, [ "/bin/bash", "-c", script ], user: user, "Env" => env, wait: deadline, deadline: deadline) do |_stream, chunk|
          chunk = chunk.to_s.b
          digest.update(chunk)
          bytes += chunk.bytesize
          room = MAX_OUTPUT_BYTES - text.bytesize
          text << chunk.byteslice(0, room) if room.positive?
          raise OutputLimitError, "Preparation phase output exceeded #{MAX_OUTPUT_BYTES} bytes" if bytes > MAX_OUTPUT_BYTES
        end
        complete = true
        raise ArgumentError, "Dependency preparation exited #{code.inspect}" unless code == 0
      ensure
        phases = Array(@build.receipt["phases"]) + [ { "phase" => phase, "exit_code" => code,
          "output_sha256" => digest.hexdigest, "output_bytes" => bytes, "output_complete" => complete,
          "output_tail" => sanitized_tail(text) } ]
        @build.update!(receipt: @build.receipt.merge("last_exit_code" => code, "phases" => phases))
      end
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
        monitor_storage_loop
      rescue StandardError => error
        @monitor_error = error
        @storage_failure = "Preparation monitoring failed or execution was disabled"
        cleanup_monitor_container(reason: "monitor_error")
      end
      @monitor.report_on_exception = false
    end

    def monitor_storage_loop
      loop do
        break if monitor_stopped?

        ActiveRecord::Base.connection_pool.with_connection do
          TenantContext.with(@account) do
            Prepare.ensure_controls!(project: @build.project, backend: @backend)
            @execution_permit&.verify!(ReviewDependencyBuild.find(@build.id), @backend)
          end
        end
        observation = @backend.backing_storage_observation
        next if valid_storage_observation?(observation)

        @storage_failure = "Backing storage reserve unavailable"
        cleanup_monitor_container(reason: "backing_storage_unavailable", observation: observation)
        break
      end
    end

    def monitor_stopped?
      @monitor_mutex.synchronize do
        @monitor_condition.wait(@monitor_mutex, MONITOR_INTERVAL_SECONDS)
        @stop_monitor
      end
    end

    def valid_storage_observation?(observation)
      observation[:available_bytes].is_a?(Numeric) && observation[:available_bytes] > 5.gigabytes && observation[:scope] && observation[:observed_at] && observation[:observed_at] >= 30.seconds.ago
    end

    def cleanup_monitor_container(reason:, observation: {})
      @monitor_stop = { "reason" => reason, "container_id" => @container.id,
        "requested_at" => Time.current.utc.iso8601(6) }
      @monitor_stop["storage"] = observation.slice(:scope, :available_bytes, :observed_at, :reason).stringify_keys if observation.present?
      @backend.delete_container(@container, force: true, deadline: 5)
    rescue Docker::Error::NotFoundError
      nil
    rescue StandardError => error
      @monitor_cleanup_error = error
    end

    def stop_monitor
      return unless @monitor

      begin
        @monitor_mutex.synchronize { @stop_monitor = true; @monitor_condition.signal }
        @monitor.join(10)
      rescue StandardError => error
        @monitor_join_error = error
      ensure
        @error ||= Timeout::Error.new("Storage monitor did not terminate") if @monitor.alive?
        @error ||= @monitor_join_error
        @error ||= @monitor_error
        @error ||= ArgumentError.new(@storage_failure) if @storage_failure
      end
    end

    def cleanup
      return @cleanup_verified = !@creation_requested unless @container

      begin
        @backend.delete_container(@container, force: true, deadline: 10)
      rescue StandardError => error
        @cleanup_error = error unless error.is_a?(Docker::Error::NotFoundError)
      ensure
        @cleanup_verified = owned_container_absent?
        @error ||= @cleanup_error unless @cleanup_verified
      end
    end

    def owned_container_absent?
      @backend.get_container(@container.id)
      false
    rescue Docker::Error::NotFoundError
      true
    rescue StandardError => error
      @cleanup_error ||= error
      false
    end

    def error_receipt(prefix, error)
      return {} unless error

      { "#{prefix}_class" => error.class.name,
        "#{prefix}_message" => AgentRun::ErrorMessageSanitizer.call(text: error.message) }
    end
  end
end
