# frozen_string_literal: true

require "fileutils"
require "open3"
require "optparse"
require "rbconfig"
require "securerandom"
require_relative "dev_worker_generations"

module Paid
  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-026
  class DevProducerWindow
    Error = WorkerAdmission::AdmissionError
    RETAINED_PRODUCERS = %w[docker_orphan_cleanup].freeze
    MAX_ENTRIES = 4096
    MAX_BYTES = 3 * 1024 * 1024
    KEY = /\A[A-Za-z0-9_-]{1,200}\z/
    WINDOW_ID = /\A[0-9a-f]{32}\z/
    MODES = %w[open status release watch].freeze

    DATABASE_PROBE = <<~'RUBY'

      require "digest"
      require "json"
      raise "Development producer window required" unless Rails.env.development?
      def producer_database_identity
        connection = GoodJob::Setting.connection
        identity = connection.select_rows(<<~SQL).first
          SELECT current_database(), inet_server_addr()::text, inet_server_port(), current_schema(), oid
          FROM pg_database WHERE datname = current_database()
        SQL
        # Unix sockets have no server address; retain their configured endpoint.
        config = GoodJob::Setting.connection_db_config.configuration_hash
        identity.concat([config[:host], config[:port]]) if identity[1].nil?
        Digest::SHA256.hexdigest(JSON.generate(identity))
      end
    RUBY

    BASELINE_PROBE = DATABASE_PROBE + <<~'RUBY'

      database_identity = producer_database_identity
      enabled = GoodJob::Setting.find_by(key: GoodJob::Setting::CRON_KEYS_ENABLED)&.value || []
      entries = GoodJob::CronEntry.all.map do |entry|
        { "key" => entry.key.to_s, "enabled_by_default" => entry.enabled_by_default?, "enabled" => entry.enabled?,
          "explicitly_enabled" => enabled.include?(entry.key.to_s) }
      end
      raise "Producer inventory exceeds its bound" if entries.length > 4096
      puts "producer_baseline:" + JSON.generate({ "database_identity" => database_identity, "entries" => entries })
    RUBY

    PAUSE_PROBE = DATABASE_PROBE + <<~'RUBY'

      request = JSON.parse($stdin.read)
      keys = request.fetch("entries")
      paused = []
      GoodJob::Setting.transaction do
        raise "Producer database changed" unless producer_database_identity == request.fetch("database_identity")
        entries = GoodJob::CronEntry.all.index_by { |entry| entry.key.to_s }
        keys.each do |key|
          entry = entries[key]
          next unless entry && entry.enabled?
          entry.disable
          paused << key
        end
      end
      puts "producer_paused:" + JSON.generate({ "database_identity" => request.fetch("database_identity"), "entries" => paused })
    RUBY

    RESTORE_PROBE = DATABASE_PROBE + <<~'RUBY'

      request = JSON.parse($stdin.read)
      baseline = request.fetch("entries")
      restored = []
      absent = []
      GoodJob::Setting.transaction do
        raise "Producer database changed" unless producer_database_identity == request.fetch("database_identity")
        entries = GoodJob::CronEntry.all.index_by { |entry| entry.key.to_s }
        baseline.each do |record|
          key = record.fetch("key")
          entry = entries[key]
          if entry.nil?
            absent << key
            next
          end
          enabled = GoodJob::Setting.find_or_create_by!(key: GoodJob::Setting::CRON_KEYS_ENABLED) { |setting| setting.value = [] }
          disabled = GoodJob::Setting.find_or_create_by!(key: GoodJob::Setting::CRON_KEYS_DISABLED) { |setting| setting.value = [] }
          enabled.value.delete(key)
          enabled.value << key if record.fetch("explicitly_enabled")
          disabled.value.delete(key)
          enabled.save!
          disabled.save!
          restored << key
        end
      end
      puts "producer_restored:" + JSON.generate({ "database_identity" => request.fetch("database_identity"),
                                                 "entries" => { "restored" => restored, "absent" => absent } })
    RUBY

    def initialize(root, environment: ENV, watch_interval: 5)
      raise Error, "invalid producer window watch interval" unless watch_interval.positive? && watch_interval <= 60

      @root = File.realpath(root)
      @environment = environment.to_h
      (@environment.keys.grep(/\AGIT_/) + DevWorkerGenerations::ENVIRONMENT_OVERRIDES).each do |name|
        @environment[name] = nil
      end
      @interval = watch_interval
      @directory = File.join(@root, "tmp")
      FileUtils.mkdir_p(@directory)
      @journal = File.join(@directory, "dev-producer-window.json")
      @lock = File.join(@directory, "dev-producer-window.lock")
    end

    def open(seconds, retained: [])
      raise Error, "producer windows require development" unless @environment.fetch("RAILS_ENV", "development") == "development"
      raise Error, "invalid producer window deadline" unless seconds.finite? && seconds.between?(60, 3600)

      retained = (RETAINED_PRODUCERS | keys(retained)).sort
      WorkerAdmission.with_controller_lock(@lock) do
        recover_previous if present?
        state = capture(seconds, retained)
        bind_watcher(state)
        pause(state)
        summary(state)
      end
    end

    def release
      WorkerAdmission.with_controller_lock(@lock) do
        raise Error, "no producer window owns this release" unless present?

        summary(restore(read))
      end
    end

    def status
      WorkerAdmission.with_controller_lock(@lock) do
        return { "phase" => "absent" } unless present?

        state = read
        restore(state) if expired?(state)
        summary(state)
      end
    end

    def watch(id)
      raise Error, "watch requires its recorded window identity" unless WINDOW_ID.match?(id)

      loop do
        delay = WorkerAdmission.with_controller_lock(@lock) do
          return unless present?

          state = read(allow_unbound: true)
          return if state["window_id"] != id || state["phase"] == "restored"
          if state["watcher"] && expired?(state)
            restore(state)
            return
          end
          state["watcher"] ? [ @interval, state["deadline"] - Time.now.to_f ].min : @interval
        end
        sleep [ delay, 0.05 ].max
      rescue Error, SystemCallError, JSON::ParserError, IOError
        sleep @interval
      end
    end

    private

    def present? = File.exist?(@journal) || File.symlink?(@journal)
    def expired?(state) = state["phase"] == "active" && Time.now.to_f >= state["deadline"]

    def recover_previous
      state = read
      raise Error, "a producer window is already active" if state["phase"] == "active" && !expired?(state)

      restore(state)
      WorkerAdmission.write_json(File.join(@directory, "dev-producer-window-#{state.fetch('window_id')}.json"), state)
      File.unlink(@journal)
    end

    def capture(seconds, retained)
      result = probe(BASELINE_PROBE, "producer_baseline:")
      baseline = validate_baseline(result.fetch("entries"))
      start = Time.now.to_f
      owned = baseline.filter_map { |entry| entry["key"] if entry["enabled"] }.sort - retained
      state = {
        "protocol" => 1, "kind" => "goodjob-producer-window", "phase" => "active",
        "window_id" => SecureRandom.hex(16), "opened_at" => start, "deadline" => start + seconds,
        "retained" => retained, "baseline" => baseline, "owned" => owned,
        "database_identity" => result.fetch("database_identity"), "owner" => process_identity(Process.pid)
      }
      validate(state, allow_unbound: true)
      raise Error, "producer journal too large" if JSON.generate(state).bytesize > MAX_BYTES - 1024

      state
    end

    def bind_watcher(state)
      WorkerAdmission.write_json(@journal, state)
      pid = Process.spawn(@environment, "setsid", RbConfig.ruby, File.realpath(__FILE__), "--workspace", @root,
        "--mode", "watch", "--window", state.fetch("window_id"), "--watch-interval", @interval.to_s,
        chdir: @root, in: File::NULL, out: File::NULL, err: File::NULL)
      state["watcher"] = process_identity(pid)
      WorkerAdmission.write_json(@journal, state)
    rescue StandardError
      File.unlink(@journal) if present?
      raise
    end

    def process_identity(pid)
      { "pid" => pid, "start_ticks" => WorkerAdmission.start_ticks(pid) }
    end

    def watcher_alive?(identity)
      process_identity(identity.fetch("pid")) == identity
    rescue Errno::ENOENT, Errno::ESRCH
      false
    end

    def pause(state)
      paused = keys(mutate(PAUSE_PROBE, "producer_paused:", state, state["owned"]))
      raise Error, "invalid pause receipt" unless (paused - state["owned"]).empty?

      state["owned"] = paused
      WorkerAdmission.write_json(@journal, state)
    rescue StandardError
      # The commit may have succeeded before the receipt was lost.
      restore(state)
      raise
    end

    def restore(state)
      return state if state["phase"] == "restored"

      records = state["baseline"].select { |entry| state["owned"].include?(entry["key"]) }
      result = mutate(RESTORE_PROBE, "producer_restored:", state, records)
      restored = keys(result.fetch("restored"))
      absent = keys(result.fetch("absent"))
      raise Error, "invalid restoration receipt" unless (restored + absent).sort == state["owned"].sort

      state.merge!("phase" => "restored", "restored" => restored, "absent" => absent, "restored_at" => Time.now.to_f)
      WorkerAdmission.write_json(@journal, state)
      state
    end

    def mutate(script, marker, state, entries)
      identity = state.fetch("database_identity")
      result = probe(script, marker, { database_identity: identity, entries: })
      raise Error, "producer window database identity mismatch" unless result["database_identity"] == identity

      result.fetch("entries")
    end

    def probe(script, marker, request = nil)
      output, status = Open3.capture2(@environment, "timeout", "--kill-after=2s", "60s", "bin/rails", "runner", script,
        chdir: @root, stdin_data: request ? JSON.generate(request) : "", err: File::NULL)
      line = output.lines.find { |candidate| candidate.start_with?(marker) }
      raise Error, "producer window probe unavailable" unless status.success? && line

      JSON.parse(line.delete_prefix(marker))
    end

    def read(allow_unbound: false)
      state = WorkerAdmission.read_json(@journal, private_file: true, limit: MAX_BYTES)
      validate(state, allow_unbound:)
      state
    end

    def validate(state, allow_unbound:)
      start = state["opened_at"]
      deadline = state["deadline"]
      unless state["protocol"] == 1 && state["kind"] == "goodjob-producer-window" &&
          %w[active restored].include?(state["phase"]) && WINDOW_ID.match?(state["window_id"].to_s) &&
          start.is_a?(Numeric) && deadline.is_a?(Numeric) && deadline.between?(start, start + 3601) &&
          /\A[0-9a-f]{64}\z/.match?(state["database_identity"].to_s)
        raise Error, "malformed producer window journal"
      end
      retained = keys(state["retained"])
      owned = keys(state["owned"])
      eligible = validate_baseline(state["baseline"]).filter_map { |entry| entry["key"] if entry["enabled"] }
      unless (owned - (eligible - retained)).empty? && (RETAINED_PRODUCERS - retained).empty?
        raise Error, "malformed producer window keys"
      end
      validate_process(state["owner"])
      validate_process(state["watcher"]) unless allow_unbound && !state["watcher"]
    end

    def validate_process(identity)
      unless identity.is_a?(Hash) && identity.keys.sort == %w[pid start_ticks] &&
          identity.values.all? { |v| v.is_a?(Integer) && v.positive? }
        raise Error, "malformed producer process identity"
      end
    end

    def keys(values)
      unless values.is_a?(Array) && values.uniq == values && values.all? { |key| key.is_a?(String) && KEY.match?(key) }
        raise Error, "malformed producer keys"
      end
      values
    end

    def validate_baseline(entries)
      unless entries.is_a?(Array) && entries.size.between?(1, MAX_ENTRIES) && entries.all? { |record| valid_entry?(record) }
        raise Error, "producer baseline unavailable"
      end
      keys(entries.map { |entry| entry["key"] })
      entries
    end

    def valid_entry?(record)
      return false unless record.is_a?(Hash) && record.keys.sort == %w[enabled enabled_by_default explicitly_enabled key]

      flags = record.values_at("enabled", "enabled_by_default", "explicitly_enabled")
      flags.all? { |value| value == true || value == false } &&
        (record["enabled_by_default"] || record["enabled"] == record["explicitly_enabled"])
    end

    def summary(state)
      result = state.except("baseline", "database_identity", "protocol", "kind")
      if state["phase"] == "active"
        result["phase"] = "controller_lost" unless watcher_alive?(state["watcher"])
        result["remaining_seconds"] = [ 0, state["deadline"] - Time.now.to_f ].max
      else
        result["remaining_seconds"] = nil
      end
      result
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    options = { deadline: 1800, retained: [], watch_interval: 5 }
    parser = OptionParser.new do |cli|
      cli.on("--workspace PATH") { |path| options[:root] = path }
      cli.on("--mode MODE", Paid::DevProducerWindow::MODES) { |mode| options[:mode] = mode }
      cli.on("--deadline SECONDS", Float) { |seconds| options[:deadline] = seconds }
      cli.on("--retain KEY") { |key| options[:retained] << key }
      cli.on("--window ID") { |id| options[:window] = id }
      cli.on("--watch-interval SECONDS", Float) { |seconds| options[:watch_interval] = seconds }
    end
    parser.parse!
    raise OptionParser::MissingArgument unless options[:root] && options[:mode] && ARGV.empty?
    if options[:mode] != "watch" && options[:window]
      raise Paid::DevProducerWindow::Error, "only watch mode accepts a window identity"
    end

    controller = Paid::DevProducerWindow.new(options[:root], watch_interval: options[:watch_interval])
    result = case options[:mode]
    when "open" then controller.open(options[:deadline], retained: options[:retained])
    when "release" then controller.release
    when "status" then controller.status
    when "watch" then controller.watch(options[:window])
    end
    puts JSON.generate(result) if result
  rescue StandardError => error
    reason = error.is_a?(Paid::DevProducerWindow::Error) ? error.message : error.class.name
    warn JSON.generate(status: "deferred", reason:)
    exit 1
  end
end
