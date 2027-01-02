# frozen_string_literal: true

require "optparse"
require_relative "dev_worker_snapshot"
require_relative "worker_admission_drain"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-024 DEVELOPMENT-ENVIRONMENT-UPDATE-025
  class DevLocalUpdates
    class Error < StandardError; end

    SETTING = "paid.autoLocalSnapshots"
    PHASES = %w[active starting handoff adopted bootstrap_starting bootstrap_draining bootstrap_activating].freeze
    INVALID_STATE = "Invalid watcher observation; repair or remove tmp/dev-local-updates/status.json"
    FAILURES = [ Error, DevWorkerSnapshot::Error, WorkerAdmission::AdmissionError, SystemCallError, JSON::ParserError, ArgumentError ].freeze

    attr_reader :child

    def self.enabled?(root)
      return false unless ENV.fetch("RAILS_ENV", "development") == "development" && ENV["PAID_EXECUTOR_REVISION"].to_s.empty?

      output, result = git(root, "config", "--local", "--bool", "--get", SETTING)
      return false if result.exitstatus == 1
      raise Error, "automatic local snapshot setting is invalid" unless result.success?

      output.strip == "true"
    end

    def self.git(root, *arguments, timeout: 30)
      environment = ENV.keys.grep(/\AGIT_/).to_h { |name| [ name, nil ] }
      Open3.capture2(environment, "timeout", "#{timeout}s", "git", "-C", root, *arguments, err: File::NULL)
    end

    def initialize(root)
      @root = File.realpath(root)
      @directory = File.join(@root, "tmp/dev-local-updates")
      FileUtils.mkdir_p(@directory, mode: 0o700)
      info = File.lstat(@directory)
      unless info.directory? && info.uid == Process.uid && (info.mode & 0o077).zero? && File.realpath(@directory) == @directory
        raise Error, "local update directory must be private and owned by this user"
      end
      @path = File.join(@directory, "status.json")
      @generation_path = File.join(@root, "tmp/dev-worker-generations/current.json")
      @state = load_state
    end

    def configure(enabled)
      raise Error, "automatic local snapshots are development-only" unless ENV.fetch("RAILS_ENV", "development") == "development"

      _, result = self.class.git(@root, "config", "--local", SETTING, enabled.to_s)
      raise Error, "could not save automatic local snapshot setting" unless result.success?
    end

    def with_lock
      flags = File::RDWR | File::CREAT | File::NOFOLLOW | File::NONBLOCK
      File.open(File.join(@directory, "watcher.lock"), flags, 0o600) do |lock|
        raise Error, "invalid control lock" unless lock.stat.file?
        raise Errno::EWOULDBLOCK unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        yield
      end
    end

    def status
      running = begin
        with_lock { false }
      rescue Errno::EWOULDBLOCK
        true
      end
      @state.merge("enabled" => self.class.enabled?(@root), "watcher_running" => running)
    end

    def publish(status, **values)
      observation = @state.merge("status" => status, **values.transform_keys(&:to_s))
      return if observation == @state

      observation["updated_at"] = Time.now.to_f
      WorkerAdmission.write_json(@path, observation)
      @state = observation
    end

    def tick(now)
      if @child && !@child.alive?
        result = @child.value.exitstatus
        @child = nil
        finish(result, now)
        return
      end
      if @state_error
        @state = load_state
        return if @state_error
      end
      unless self.class.enabled?(@root)
        @observed = @changed_at = nil
        publish("disabled") unless @child
        return
      end
      branch, result = self.class.git(@root, "branch", "--show-current")
      raise Error, "automatic local snapshots require main" unless result.success? && branch.strip == "main"

      state = generation unless @child
      recover = state && (state["phase"] != "active" || !jobs_adopted?(state))
      observe(now) unless recover
      if state && !recover && !state["local_snapshot"] && adopted_main?(state)
        return publish("verified", result: "verified", next_attempt_at: 0, reason: nil, updater_pid: nil,
          signature: @observed, revision: state.fetch("target"))
      end
      return if @child || waiting?(now, recover)

      @attempt_signature = recover ? @state["signature"] : @observed
      @child = launch(recover ? "--recover" : "--snapshot")
      publish("adopting", result: "pending", signature: @attempt_signature, next_attempt_at: now + 30, updater_pid: @child.pid)
    rescue *FAILURES => error
      reason = error.is_a?(Error) || error.is_a?(DevWorkerSnapshot::Error) ? error.message : error.class.name
      publish("deferred", result: "deferred", signature: @attempt_signature || @observed,
        next_attempt_at: now + 300, reason: reason, updater_pid: @child&.pid)
    end

    def watch
      with_lock do
        IO.pipe do |reader, writer|
          %w[INT TERM].each { |signal| Signal.trap(signal) { writer.write_nonblock(".", exception: false) } }
          loop do
            tick(Time.now.to_f)
            break if IO.select([ reader ], nil, nil, 5)
          end
        end
      end
    end

    private

    def read_metadata(path)
      return {} unless File.exist?(path) || File.symlink?(path)

      WorkerAdmission.read_json(path, private_file: true)
    end

    def load_state
      state = read_metadata(@path)
      delay = state.fetch("next_attempt_at", 0)
      unless delay.is_a?(Numeric) && delay.between?(0, 2**53) &&
          (state["signature"].nil? || state["signature"].is_a?(String)) &&
          [ nil, "verified", "pending", "deferred" ].include?(state["result"])
        raise Error, INVALID_STATE
      end
      @state_error = false
      state
    rescue *FAILURES
      @state_error = true
      { "status" => "deferred", "reason" => INVALID_STATE }
    end

    def signature
      fingerprint, files = DevWorkerSnapshot.new(@root).inputs
      @clean_input = files.empty?
      fingerprint
    end

    def observe(now)
      current = signature
      return if current == @observed

      @observed = current
      @changed_at = now
    end

    def waiting?(now, recover)
      same = @state["signature"] == @observed
      if !recover && same && @state["result"] == "verified"
        return true if adopted_snapshot == { signature: @observed, revision: @state["revision"] }
      end
      return true if (recover || @state["result"] == "pending" || same) && now < @state.fetch("next_attempt_at", 0)
      return false if recover || now - @changed_at >= 10

      publish("waiting")
      true
    end

    def generation
      return unless File.exist?(@generation_path) || File.symlink?(@generation_path)

      state = read_metadata(@generation_path)
      phase = state["phase"]
      if %w[maintenance stopped].include?(phase)
        return state if state["schema_update"].is_a?(Hash)

        raise Error, "recorded maintenance requires explicit operator recovery"
      end
      raise Error, "unknown generation phase" unless PHASES.include?(phase)
      raise Error, "malformed GoodJob adoption metadata" unless state.fetch("good_job_adoption", {}).is_a?(Hash)

      state
    end

    def jobs_adopted?(state)
      jobs = state.fetch("good_job_adoption", {})
      jobs["status"] == "adopted" && jobs["target"] == state["target"]
    end

    def adopted_main?(state)
      return false unless @clean_input

      target = state.fetch("target")
      return false unless target.is_a?(String) && DevWorkerSnapshot::REVISION.match?(target)

      head, result = self.class.git(@root, "rev-parse", "HEAD", timeout: 5)
      return false unless result.success? && head.strip == target

      source = state.fetch("source")
      raise Error, "managed source must be separate from the primary checkout" if File.realpath(source) == @root

      verify_source(source, target)
      verify_source(@root, target)
      generation == state
    end

    def adopted_snapshot
      state = generation
      return unless state && state["phase"] == "active" && state["local_snapshot"] == true

      snapshot = state.fetch("snapshot", {})
      raise Error, "malformed snapshot metadata" unless snapshot.is_a?(Hash)
      return if snapshot["capture_mode"] == "commit"

      target = state["target"]
      fingerprint = snapshot["primary_signature"]
      unless target.is_a?(String) && DevWorkerSnapshot::REVISION.match?(target) && snapshot["revision"] == target &&
          fingerprint.is_a?(String) && fingerprint.match?(/\A[0-9a-f]{64}\z/)
        raise Error, "snapshot adoption identity is incomplete"
      end
      return unless jobs_adopted?(state)

      verify_source(state["source"], target)
      { signature: fingerprint, revision: target }
    end

    def verify_source(source, target)
      raise Error, "snapshot source identity is incomplete" unless source.is_a?(String) && source.start_with?("/")

      revision, head_status = self.class.git(source, "rev-parse", "HEAD", timeout: 5)
      changes, tree_status = self.class.git(source, "status", "--porcelain", "--untracked-files=normal", timeout: 5)
      unless head_status.success? && tree_status.success? && revision.strip == target && changes.empty?
        raise Error, "replacement source must remain a clean, fixed revision"
      end
    end

    def launch(action)
      environment = ENV.keys.grep(/\AGIT_/).to_h { |name| [ name, nil ] }
      environment.merge!("DEV_UPDATE_TRIGGER_SOURCE" => "local_source_watcher", "RAILS_ENV" => "development")
      pid = Process.spawn(environment, File.join(@root, "bin/dev-update"), action,
        chdir: @root, in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true, close_others: true)
      Process.detach(pid)
    end

    def finish(result, now)
      if result == 0
        adopted = adopted_snapshot
        unless adopted
          state = generation
          if state && state["phase"] == "active" && !state["local_snapshot"] && jobs_adopted?(state)
            observe(now)
            adopted = { signature: @observed, revision: state.fetch("target") } if adopted_main?(state)
          end
        end
        raise Error, "updater completed without verified full-workspace snapshot evidence" unless adopted

        publish("verified", result: "verified", next_attempt_at: 0, reason: nil, updater_pid: nil, **adopted)
      else
        outcome = result == 2 ? "pending" : "deferred"
        publish(outcome, result: outcome, signature: @attempt_signature, next_attempt_at: now + (result == 2 ? 30 : 300),
          updater_pid: nil, reason: "See log/dev-update/dev-update.log and the generation journal")
      end
    end

    def self.run(arguments)
      root = File.expand_path("../..", __dir__)
      actions = []
      parser = OptionParser.new do |cli|
        cli.on("--workspace PATH") { |path| root = path }
        %w[enable disable status watch].each { |action| cli.on("--#{action}") { actions << action } }
      end
      parser.parse!(arguments)
      raise Error, "choose one of --enable, --disable, --status or --watch" unless actions.one? && arguments.empty?

      watcher = new(root)
      if actions.first == "watch"
        watcher.watch
      else
        watcher.configure(actions.first == "enable") unless actions.first == "status"
        puts JSON.generate(watcher.status)
      end
      0
    rescue *FAILURES => error
      warn JSON.generate(status: "deferred", reason: error.is_a?(Error) ? error.message : error.class.name)
      1
    end
  end
end

exit Paid::DevLocalUpdates.run(ARGV) if $PROGRAM_NAME == __FILE__
