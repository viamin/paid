# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"
require "securerandom"
require "uri"

# RDR-087 durable-service migration and recovery qualification recipe for
# issue #6287. Executes one bounded, isolated PostgreSQL data-format
# transition (v1 -> v2) on disposable per-run databases of the provided
# PostgreSQL service: verified backup restore, pre/post-upgrade writes,
# custom-configuration preservation, injected migration/canary failures and
# zero-acknowledged-write-loss forward recovery. Plain Ruby, stdlib only.
# The operating database is never mutated: only read-only fingerprints and
# cluster-level CREATE/DROP of q6287-prefixed disposable fixtures.
# Mode: Full LID 1.3.0.
# @spec UPGRADE-026 UPGRADE-027 UPGRADE-038
module CoordinatedUpgrades
  module PgRecoveryRecipe
    PRE_UPGRADE_WRITES = 25
    POST_BACKUP_WRITES = 10
    NEW_FORMAT_WRITES = 15
    CONNECTION_LIMIT = 3
    STATEMENT_TIMEOUT_MS = 15_000
    LOCK_TIMEOUT_MS = 10_000
    IDLE_TX_TIMEOUT_MS = 15_000
    COMMAND_TIMEOUT_S = 60
    DUMP_MAX_BYTES = 16 * 1024 * 1024
    RECOVERY_WINDOW_MAX_S = 180
    INJECTION_GUC = "q6287.inject_migration_failure"
    BASE_PGOPTIONS = [
      "-c statement_timeout=#{STATEMENT_TIMEOUT_MS}",
      "-c lock_timeout=#{LOCK_TIMEOUT_MS}",
      "-c idle_in_transaction_session_timeout=#{IDLE_TX_TIMEOUT_MS}",
      "-c timezone=UTC",
      "-c datestyle=ISO,MDY"
    ].freeze
    MUTATING_SQL = /\A\s*(insert|update|delete|create|alter|drop|truncate|grant|revoke|copy|reindex|cluster)\b/i
    CLUSTER_DDL_ON_FIXTURE = /\A\s*(create|drop|alter)\s+database\s+(if\s+exists\s+)?"?q6287_[a-z0-9_]+"?/i
    CUSTOM_CONFIG_SQL = [
      "ALTER DATABASE %<db>s SET search_path TO 'public'",
      "ALTER DATABASE %<db>s SET work_mem TO '8MB'",
      "ALTER DATABASE %<db>s SET statement_timeout TO '9500ms'"
    ].freeze

    class Error < StandardError; end
    class GuardBlocked < Error; end
    class AssertionError < Error; end

    CommandResult = Struct.new(:argv, :exit_code, :stdout, :stderr, :duration_ms)

    def self.run(argv)
      options = Options.parse(argv)
      Scenario.new(options).execute
    rescue Error => e
      warn "recipe failed: #{e.class}: #{e.message}"
      1
    end

    Options = Struct.new(:database_url, :tag, :receipt_out, keyword_init: true) do
      def self.parse(argv)
        options = new
        until argv.empty?
          option = argv.shift
          case option
          when "--database-url" then options.database_url = argv.shift
          when "--tag" then options.tag = argv.shift
          when "--receipt-out" then options.receipt_out = argv.shift
          else raise Error, "unknown argument: #{option}"
          end
        end
        options.database_url ||= ENV.fetch("DATABASE_URL", nil)
        raise Error, "no --database-url and no DATABASE_URL" unless options.database_url

        options.tag ||= "run#{ENV.fetch('AGENT_RUN_ID', Process.pid)}"
        options.tag = options.tag.to_s.downcase.gsub(/[^a-z0-9]/, "").slice(0, 16)
        raise Error, "tag must stay alphanumeric" if options.tag.empty?

        options.receipt_out ||= File.join(Dir.tmpdir, "q6287-#{options.tag}-receipt.json")
        options
      end
    end

    # Connection identity parsed from a postgres URL with PG* fallback.
    class Connection
      attr_reader :host, :port, :user, :password, :protected_database

      def self.build(url)
        uri = URI.parse(url)
        raise Error, "unsupported URL scheme #{uri.scheme}" unless uri.scheme == "postgres"

        new(
          host: uri.host || ENV.fetch("PGHOST", "localhost"),
          port: uri.port || Integer(ENV.fetch("PGPORT", "5432")),
          user: uri.user || ENV.fetch("PGUSER", nil),
          password: uri.password || ENV.fetch("PGPASSWORD", nil),
          protected_database: uri.path&.delete_prefix("/") || ENV.fetch("PGDATABASE", nil)
        )
      end

      def initialize(host:, port:, user:, password:, protected_database:)
        @host = host
        @port = port
        @user = user
        @password = password
        @protected_database = protected_database
        raise Error, "no database user in URL or PGUSER" unless user
      end

      def maintenance_database
        "postgres"
      end

      def base_args
        [ "-h", host, "-p", port.to_s, "-U", user ]
      end

      def identity
        { "host" => host, "port" => port, "user" => user, "protected_database" => protected_database }
      end
    end

    # Runs psql/pg_dump/pg_restore with bounded timeouts, records every
    # command in the receipt, and structurally blocks mutating SQL outside
    # the disposable fixture databases.
    class CommandRunner
      def initialize(connection:, receipt:, fixture_databases:)
        @connection = connection
        @receipt = receipt
        @fixture_databases = fixture_databases
        @database_targets = []
      end

      attr_reader :database_targets

      def tool(bin, args, db: nil, extra_pgoptions: [], record: true, skip_connection_args: false)
        argv = [ bin ]
        argv += @connection.base_args unless skip_connection_args
        argv += [ "-d", db ] if db
        argv += args
        result = execute(argv, env(extra_pgoptions))
        @database_targets << db if db
        if record
          @receipt.record_command(argv: result.argv, exit_code: result.exit_code,
                                   duration_ms: result.duration_ms, stdout: result.stdout, stderr: result.stderr)
        end
        result
      end

      def exec(db, sql, record: true)
        guard_mutation(db, sql)
        tool("psql", [ "-X", "-v", "ON_ERROR_STOP=1", "-c", sql ], db: db, record: record)
      end

      def file(db, path, extra_pgoptions: [])
        guard_mutation(db, File.read(path))
        tool("psql", [ "-X", "-v", "ON_ERROR_STOP=1", "-f", path ], db: db, extra_pgoptions: extra_pgoptions)
      end

      def query(db, sql)
        guard_mutation(db, sql)
        result = tool("psql", [ "-X", "-A", "-t", "-c", sql ], db: db)
        raise Error, "query failed: #{sql.slice(0, 80)} => #{result.stderr.slice(0, 200)}" unless result.exit_code.zero?

        result.stdout
      end

      def scalar(db, sql)
        query(db, sql).strip
      end

      def digest(db, sql)
        guard_mutation(db, sql)
        result = tool("psql", [ "-X", "-c", sql ], db: db)
        raise Error, "digest query failed: #{result.stderr.slice(0, 200)}" unless result.exit_code.zero?

        Digest::SHA256.hexdigest(result.stdout)
      end

      private

      def guard_mutation(db, sql)
        return if @fixture_databases.include?(db)
        return unless MUTATING_SQL.match?(sql)
        return if db == @connection.maintenance_database && CLUSTER_DDL_ON_FIXTURE.match?(sql)

        raise Error, "mutating SQL blocked outside fixture databases (#{db}): #{sql.slice(0, 80)}"
      end

      def env(extra_pgoptions)
        options = (BASE_PGOPTIONS + extra_pgoptions).join(" ")
        env = { "PGOPTIONS" => options }
        env["PGPASSWORD"] = @connection.password if @connection.password
        env
      end

      def execute(argv, env)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        stdout, stderr, exit_code = run_with_timeout(argv, env)
        duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
        CommandResult.new(argv, exit_code, stdout, stderr, duration_ms)
      end

      def run_with_timeout(argv, env)
        Open3.popen3(env, *argv) do |stdin, out, err, waiter|
          stdin.close
          readers = [ out, err ].map { |pipe| Thread.new { pipe.read } }
          unless waiter.join(COMMAND_TIMEOUT_S)
            Process.kill("KILL", waiter.pid)
            waiter.join
            readers.each(&:join)
            raise Error, "command exceeded #{COMMAND_TIMEOUT_S}s: #{argv.first}"
          end
          readers.each(&:join)
          [ readers[0].value, readers[1].value, waiter.value.exitstatus ]
        end
      end
    end

    # A single receipt step with assertion recording.
    class StepView
      def initialize(step)
        @step = step
      end

      def assert(id, condition, detail = nil)
        @step["assertions"] << { "id" => id, "passed" => condition ? true : false, "detail" => detail }
        raise AssertionError, "#{@step['name']}: #{id}: #{detail}" unless condition
      end

      def note(text)
        (@step["notes"] ||= []) << text
      end

      def finish(status)
        @step["status"] = status
      end
    end

    # Accumulates the qualification receipt and writes it without credentials.
    class Receipt
      def initialize(connection:, recipe_sha256:)
        @password = connection.password
        @current_step = nil
        @data = {
          "recipe" => {
            "name" => "coordinated-upgrades-pg-recovery", "version" => "1.0.0",
            "tracking_issue" => 6287, "rdr" => "RDR-087",
            "spec_ids" => %w[UPGRADE-026 UPGRADE-027 UPGRADE-038],
            "recipe_sha256" => recipe_sha256, "mode" => "Full LID 1.3.0"
          },
          "environment" => { "connection" => connection.identity },
          "classification" => {},
          "steps" => [],
          "write_accounting" => {},
          "custom_config" => {},
          "verified_restore" => {},
          "injected_failures" => {},
          "invalid_rollback_rejections" => {},
          "recovery" => {},
          "cleanup" => {},
          "coverage_claim" => {},
          "overall_status" => "incomplete"
        }
      end

      def [](key)
        @data[key]
      end

      def []=(key, value)
        @data[key] = value
      end

      def open_step(name)
        step = { "name" => name, "status" => "running", "assertions" => [], "commands" => [] }
        @data["steps"] << step
        @current_step = step
        yield StepView.new(step)
        step
      end

      def record_command(argv:, exit_code:, duration_ms:, stdout:, stderr:)
        return unless @current_step

        @current_step["commands"] << {
          "argv" => argv.join(" "), "exit_code" => exit_code, "duration_ms" => duration_ms,
          "stdout_tail" => stdout.to_s.slice(0, 400), "stderr_tail" => stderr.to_s.slice(0, 400)
        }
      end

      def write(path, status:, error: nil)
        @data["overall_status"] = status
        @data["error"] = "#{error.class}: #{error.message}" if error
        json = JSON.pretty_generate(@data)
        raise Error, "receipt would contain the database password; refusing to write" if @password && json.include?(@password)

        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, json)
        json
      end
    end

    # Journal-first durable writer: records each write outside the service
    # volume before committing it to the service, then marks it acknowledged.
    class ServiceWriter
      def initialize(runner:, service_database:, journal_database:)
        @runner = runner
        @service_database = service_database
        @journal_database = journal_database
      end

      def fenced?
        @runner.scalar(@service_database, "SELECT current_setting('default_transaction_read_only')") == "on"
      end

      def write(write_id:, kind:, payload:, wrote_at:)
        return :refused if fenced?

        @runner.exec(@journal_database,
                     "INSERT INTO write_journal (write_id, write_kind, payload, journaled_at) " \
                     "VALUES ('#{write_id}', '#{kind}', '#{payload}'::jsonb, '#{wrote_at}')",
                     record: false)
        service_insert(write_id, payload, wrote_at, kind)
        @runner.exec(@journal_database,
                     "UPDATE write_journal SET journal_state = 'acknowledged', " \
                     "acknowledged_at = now() WHERE write_id = '#{write_id}'",
                     record: false)
        :acknowledged
      end

      private

      def service_insert(write_id, payload, wrote_at, kind)
        sql = +"BEGIN;\n" \
              "INSERT INTO events (write_id, payload, created_at) " \
              "VALUES ('#{write_id}', '#{payload}'::jsonb, '#{wrote_at}');\n"
        sql << "INSERT INTO event_tags (write_id, tag, created_at) " \
               "VALUES ('#{write_id}', 'new-format', '#{wrote_at}');\n" if kind == "post_upgrade"
        sql << "COMMIT;"
        @runner.exec(@service_database, sql, record: false)
      end
    end

    # Read-path probes: the v2 canary validates the new format; the v1 reader
    # models an old binary whose invariants the new format violates.
    class FormatProbes
      V1_CHECKS = {
        "format_marker_rows" => "SELECT count(*) FROM events WHERE payload ? 'format'",
        "format_version_column" =>
          "SELECT count(*) FROM information_schema.columns WHERE table_name = 'events' AND column_name = 'format_version'",
        "event_tags_table" => "SELECT count(*) FROM information_schema.tables WHERE table_name = 'event_tags'"
      }.freeze
      V2_CHECKS = {
        "format_version_distinct_rows" => "SELECT count(*) FROM events WHERE format_version <> 2",
        "format_marker_distinct_rows" => "SELECT count(*) FROM events WHERE payload->>'format' IS DISTINCT FROM 'v2'",
        "event_tags_readable" => "SELECT count(*) FROM event_tags"
      }.freeze

      def initialize(runner:)
        @runner = runner
      end

      def v1_reader(db)
        checks = V1_CHECKS.to_h { |name, sql| [ name, Integer(@runner.scalar(db, sql)) ] }
        { "passed" => checks.values.sum.zero?, "checks" => checks }
      end

      def v2_canary(db)
        checks = V2_CHECKS.to_h { |name, sql| [ name, Integer(@runner.scalar(db, sql)) ] }
        passed = checks["format_version_distinct_rows"].zero? && checks["format_marker_distinct_rows"].zero?
        { "passed" => passed, "checks" => checks }
      end
    end

    # The v1 -> v2 data-format migration. Transactional: an injected failure
    # after partial work rolls every statement back.
    class Migration
      def initialize(runner:, service_database:, workdir:)
        @runner = runner
        @service_database = service_database
        @path = File.join(workdir, "migration_v1_v2.sql")
        File.write(@path, <<~SQL)
          BEGIN TRANSACTION READ WRITE;
          ALTER TABLE events ADD COLUMN format_version integer NOT NULL DEFAULT 2;
          UPDATE events SET payload = payload || '{"format":"v2"}'::jsonb WHERE NOT (payload ? 'format');
          UPDATE service_config SET value = '2', updated_at = now() WHERE key = 'format_version';
          CREATE TABLE event_tags (
            write_id uuid NOT NULL REFERENCES events (write_id),
            tag text NOT NULL,
            created_at timestamptz NOT NULL,
            PRIMARY KEY (write_id, tag)
          );
          DO $q$
          BEGIN
            IF current_setting('#{INJECTION_GUC}', true) = 'on' THEN
              RAISE EXCEPTION 'q6287 injected migration failure after partial backfill';
            END IF;
          END
          $q$;
          COMMIT;
        SQL
      end

      def call(injected:, authorized: true)
        raise GuardBlocked, "durable target requires a verified backup before migration" unless authorized

        extra = injected ? [ "-c #{INJECTION_GUC}=on" ] : []
        @runner.file(@service_database, @path, extra_pgoptions: extra)
      end

      def rolled_back_cleanly?(expected_rows)
        rolled = {
          column: Integer(@runner.scalar(@service_database, COLUMNS_SQL)),
          markers: Integer(@runner.scalar(@service_database, "SELECT count(*) FROM events WHERE payload ? 'format'")),
          tags: Integer(@runner.scalar(@service_database, TABLES_SQL)),
          rows: Integer(@runner.scalar(@service_database, "SELECT count(*) FROM events")),
          version: @runner.scalar(@service_database, "SELECT value FROM service_config WHERE key = 'format_version'")
        }
        rolled[:column].zero? && rolled[:markers].zero? && rolled[:tags].zero? &&
          rolled[:version] == "1" && rolled[:rows] == expected_rows
      end

      def applied_cleanly?(expected_rows)
        applied = {
          column: Integer(@runner.scalar(@service_database, COLUMNS_SQL)),
          bad: Integer(@runner.scalar(@service_database, "SELECT count(*) FROM events WHERE format_version <> 2")),
          markers: Integer(@runner.scalar(@service_database, "SELECT count(*) FROM events WHERE payload ? 'format'")),
          rows: Integer(@runner.scalar(@service_database, "SELECT count(*) FROM events")),
          tags: Integer(@runner.scalar(@service_database, "SELECT count(*) FROM event_tags")),
          version: @runner.scalar(@service_database, "SELECT value FROM service_config WHERE key = 'format_version'")
        }
        applied[:column] == 1 && applied[:bad].zero? && applied[:markers] == applied[:rows] &&
          applied[:rows] == expected_rows && applied[:tags].zero? && applied[:version] == "2"
      end

      COLUMNS_SQL =
        "SELECT count(*) FROM information_schema.columns WHERE table_name = 'events' AND column_name = 'format_version'"
      TABLES_SQL = "SELECT count(*) FROM information_schema.tables WHERE table_name = 'event_tags'"
      private_constant :COLUMNS_SQL, :TABLES_SQL
    end

    # Orchestrates the bounded qualification scenario.
    class Scenario
      def initialize(options)
        @options = options
        @connection = Connection.build(options.database_url)
        @service_database = "q6287_#{options.tag}_service"
        @journal_database = "q6287_#{options.tag}_journal"
        @scratch_database = "q6287_#{options.tag}_scratch"
        @invalid_database = "q6287_#{options.tag}_invalid"
        @recovered_database = "q6287_#{options.tag}_recovered"
        @fixture_databases = [ @service_database, @journal_database, @scratch_database,
                              @invalid_database, @recovered_database ].freeze
        @workdir = File.dirname(options.receipt_out)
        @backup_verified = false
        @captured_config = []
        @unavailability = []
        receipt = Receipt.new(connection: @connection,
                              recipe_sha256: Digest::SHA256.file(__FILE__).hexdigest)
        @receipt = receipt
        @runner = CommandRunner.new(connection: @connection, receipt: receipt,
                                    fixture_databases: @fixture_databases)
        @writer = ServiceWriter.new(runner: @runner, service_database: @service_database,
                                    journal_database: @journal_database)
        @probes = FormatProbes.new(runner: @runner)
      end

      def execute
        FileUtils.mkdir_p(@workdir)
        run_steps
        @receipt.write(@options.receipt_out, status: "passed")
        0
      rescue Error => e
        begin
          @receipt.write(@options.receipt_out, status: "failed", error: e)
        rescue Error
          nil
        end
        emergency_cleanup
        raise
      end

      private

      def emergency_cleanup
        @fixture_databases.each do |db|
          begin
            drop_database(db)
          rescue Error
            nil
          end
        end
        FileUtils.rm_f(Dir.glob(File.join(@workdir, "q6287_#{@options.tag}_*")))
      end

      def run_steps
        preflight
        provision
        pre_upgrade_writes
        backup_gate_guard
        backup_and_verify_restore
        post_backup_writes
        quiesce
        migrate_with_injected_failure
        migrate
        unquiesce
        new_format_writes
        invalid_rollback_old_binary
        canary_failure_injection
        recover
        invalid_rollback_blind_snapshot
        final_accounting
        cleanup
      end

      def preflight
        @receipt.open_step("preflight") do |step|
          server = server_identity
          step.assert("server-identity", !server["version"].to_s.empty?, server["version"].to_s.slice(0, 80))
          clients = client_identity
          step.assert("client-identity", clients.values.all? { |v| v.include?("PostgreSQL") }, clients.inspect)
          @receipt["environment"]["server"] = server
          @receipt["environment"]["client_tools"] = clients
          @receipt["environment"]["runner"] = runner_identity
          @receipt["environment"]["operating_database"] = {
            "name" => @connection.protected_database,
            "fingerprint_before" => fingerprint(@connection.protected_database),
            "database_list_before" => database_list
          }
          @receipt["resource_limits"] = resource_limits
          @receipt["coverage_claim"] = coverage_claim
          step.finish("ok")
        end
      end

      def provision
        @receipt.open_step("provision") do |step|
          @fixture_databases.each { |db| drop_database(db) }
          create_database(@service_database)
          create_database(@journal_database)
          CUSTOM_CONFIG_SQL.each { |template| @runner.exec(@service_database, format(template, db: @service_database)) }
          @captured_config = database_config(@service_database)
          step.assert("custom-config-captured", @captured_config.size == CUSTOM_CONFIG_SQL.size, @captured_config.inspect)
          @runner.exec(@service_database, <<~SQL)
            CREATE TABLE service_config (
              key text PRIMARY KEY,
              value text NOT NULL,
              updated_at timestamptz NOT NULL DEFAULT now()
            );
            INSERT INTO service_config (key, value) VALUES ('format_version', '1');
            CREATE TABLE events (
              write_id uuid PRIMARY KEY,
              payload jsonb NOT NULL,
              created_at timestamptz NOT NULL
            );
          SQL
          @runner.exec(@journal_database, <<~SQL)
            CREATE TABLE write_journal (
              write_id uuid PRIMARY KEY,
              write_kind text NOT NULL,
              payload jsonb NOT NULL,
              journal_state text NOT NULL DEFAULT 'recorded',
              journaled_at timestamptz NOT NULL,
              acknowledged_at timestamptz
            );
          SQL
          declared = @runner.query(@service_database, "SELECT value FROM service_config WHERE key = 'durability_class'")
          step.assert("durability-unclassified", declared.strip.empty?, "classification key must be absent")
          @receipt["classification"] = {
            "declared" => nil, "resolved" => "durable",
            "rule" => "resources without explicit disposable classification are treated as durable"
          }
          step.finish("ok")
        end
      end

      def pre_upgrade_writes
        @receipt.open_step("pre_upgrade_writes") do |step|
          write_batch(:pre_upgrade, PRE_UPGRADE_WRITES)
          step.assert("acknowledged-pre-upgrade", journal_acknowledged == PRE_UPGRADE_WRITES, journal_counts)
          step.assert("events-pre-upgrade", events_count == PRE_UPGRADE_WRITES, events_count.to_s)
          step.finish("ok")
        end
      end

      def backup_gate_guard
        @receipt.open_step("backup_gate_guard") do |step|
          rows_before = events_count
          migration = build_migration
          blocked = begin
            migration.call(injected: false, authorized: @backup_verified)
            false
          rescue GuardBlocked
            true
          end
          step.assert("durable-requires-verified-restore", blocked, "guard must block before any migration SQL runs")
          step.assert("no-mutation-while-blocked", events_count == rows_before, events_count.to_s)
          step.finish("blocked_as_required")
        end
      end

      def backup_and_verify_restore
        dump_path = File.join(@workdir, "q6287_#{@options.tag}_backup.pgdump")
        @receipt.open_step("backup") do |step|
          result = @runner.tool("pg_dump", [ "--format=custom", "--file", dump_path ], db: @service_database)
          step.assert("pg_dump-exit", result.exit_code.zero?, result.stderr.slice(0, 200))
          dump_bytes = File.size(dump_path)
          step.assert("dump-bounded", dump_bytes < DUMP_MAX_BYTES, "#{dump_bytes} bytes")
          list = @runner.tool("pg_restore", [ "--list", dump_path ])
          step.assert("dump-toc-readable", list.exit_code.zero?, list.stderr.slice(0, 200))
          @backup = { "path" => dump_path, "sha256" => Digest::SHA256.file(dump_path).hexdigest, "bytes" => dump_bytes,
                     "toc_entries" => list.stdout.lines.count }
          @receipt["backup"] = @backup
          step.finish("ok")
        end
        @receipt.open_step("verified_restore") do |step|
          create_database(@scratch_database)
          restored = @runner.tool("pg_restore", [ "--dbname", @scratch_database, dump_path ])
          step.assert("pg_restore-exit", restored.exit_code.zero?, restored.stderr.slice(0, 200))
          source_digests = table_digests(@service_database)
          restored_digests = table_digests(@scratch_database)
          digests_match = source_digests == restored_digests
          step.assert("restore-digests-match", digests_match, { source: source_digests, restored: restored_digests }.inspect)
          step.assert("pgdump-omits-database-settings", database_config(@scratch_database).empty?,
                      "plain pg_dump does not carry ALTER DATABASE settings")
          reapply_config(@scratch_database)
          step.assert("config-reapplied", database_config(@scratch_database) == @captured_config,
                      database_config(@scratch_database).inspect)
          @backup_verified = true
          @receipt["verified_restore"] = {
            "database" => @scratch_database, "digests" => restored_digests, "digests_match" => digests_match,
            "custom_config_initially_empty" => true, "custom_config_reapplied_and_equal" => true
          }
          step.finish("ok")
        end
      end

      def post_backup_writes
        @receipt.open_step("post_backup_writes") do |step|
          write_batch(:pre_upgrade, POST_BACKUP_WRITES)
          step.assert("acknowledged-post-backup", journal_acknowledged == PRE_UPGRADE_WRITES + POST_BACKUP_WRITES,
                      journal_counts)
          step.finish("ok")
        end
      end

      def quiesce
        @receipt.open_step("quiesce") do |step|
          fence(on: true)
          step.assert("fence-enforced", @writer.fenced?, "new sessions must be read-only")
          step.assert("journal-caught-up", pending_journal.zero?, journal_counts)
          refused = @writer.write(write_id: SecureRandom.uuid, kind: "pre_upgrade",
                                  payload: JSON.generate(sample_payload("pre-upgrade", 0)),
                                  wrote_at: write_timestamp)
          step.assert("fence-refuses-writes", refused == :refused, refused.to_s)
          step.assert("refused-not-journaled", journal_acknowledged == PRE_UPGRADE_WRITES + POST_BACKUP_WRITES,
                      journal_counts)
          @fence_started_at = Time.now.utc
          step.note("planned unavailability window starts at quiesce")
          step.finish("ok")
        end
      end

      def migrate_with_injected_failure
        @receipt.open_step("migration_failure_injection") do |step|
          expected = PRE_UPGRADE_WRITES + POST_BACKUP_WRITES
          migration = build_migration
          outcome = migration.call(injected: true)
          step.assert("injected-migration-fails", !outcome.exit_code.zero?, outcome.stderr.slice(0, 200))
          step.assert("rollback-clean", migration.rolled_back_cleanly?(expected), "state must equal pre-migration")
          step.assert("journal-intact", journal_acknowledged == expected, journal_counts)
          @receipt["injected_failures"]["migration_failure"] = {
            "status" => "rolled_back_cleanly", "injection" => INJECTION_GUC, "exit_code" => outcome.exit_code,
            "stderr_tail" => outcome.stderr.slice(0, 200)
          }
          step.finish("ok")
        end
      end

      def migrate
        @receipt.open_step("migration") do |step|
          expected = PRE_UPGRADE_WRITES + POST_BACKUP_WRITES
          migration = build_migration
          outcome = migration.call(injected: false)
          step.assert("migration-applies", outcome.exit_code.zero? && migration.applied_cleanly?(expected),
                      outcome.stderr.slice(0, 200))
          step.finish("ok")
        end
      end

      def unquiesce
        @receipt.open_step("unquiesce") do |step|
          fence(on: false)
          step.assert("fence-released", !@writer.fenced?, "new sessions must be read-write")
          window = (Time.now.utc - @fence_started_at).round(3)
          @unavailability << { "phase" => "planned_upgrade", "seconds" => window }
          step.assert("planned-window-bounded", window < RECOVERY_WINDOW_MAX_S, window.to_s)
          step.finish("ok")
        end
      end

      def new_format_writes
        @receipt.open_step("new_format_writes") do |step|
          write_batch(:post_upgrade, NEW_FORMAT_WRITES)
          total = PRE_UPGRADE_WRITES + POST_BACKUP_WRITES + NEW_FORMAT_WRITES
          step.assert("acknowledged-new-format", journal_acknowledged == total, journal_counts)
          step.assert("new-format-rows", events_count == total, events_count.to_s)
          tags = Integer(@runner.scalar(@service_database, "SELECT count(*) FROM event_tags"))
          step.assert("new-format-tags", tags == NEW_FORMAT_WRITES, tags.to_s)
          @live_digest = v2_digest(@service_database)
          step.finish("ok")
        end
      end

      def invalid_rollback_old_binary
        @receipt.open_step("invalid_rollback_old_binary") do |step|
          probe = @probes.v1_reader(@service_database)
          step.assert("old-binary-cannot-read-new-format", !probe["passed"], probe["checks"].inspect)
          @receipt["invalid_rollback_rejections"]["old_binary_on_upgraded_volume"] = {
            "rejected" => true, "demonstrated" => true, "probe" => probe,
            "reason" => "restarting an old binary against the upgraded volume is not a valid rollback"
          }
          step.finish("rejected_as_required")
        end
      end

      def canary_failure_injection
        @receipt.open_step("canary_failure_injection") do |step|
          probe = @probes.v1_reader(@service_database)
          step.assert("canary-fails", !probe["passed"], probe["checks"].inspect)
          fence(on: true)
          step.assert("failed-generation-fenced", @writer.fenced?, "failed generation must stop taking writes")
          @incident_started_at = Time.now.utc
          @receipt["injected_failures"]["canary_failure"] = {
            "status" => "adoption_blocked_then_recovered",
            "detected" => "stale v1 consumer failed the new-format canary after new-format writes",
            "probe" => probe
          }
          step.finish("adoption_blocked")
        end
      end

      def recover
        @receipt.open_step("recovery") do |step|
          create_database(@recovered_database)
          restored = @runner.tool("pg_restore", [ "--dbname", @recovered_database, @backup.fetch("path") ])
          step.assert("recovery-restore", restored.exit_code.zero?, restored.stderr.slice(0, 200))
          reapply_config(@recovered_database)
          step.assert("recovery-config-preserved", database_config(@recovered_database) == @captured_config,
                      database_config(@recovered_database).inspect)
          replayed = replay_events
          step.assert("replay-events-inserted",
                      replayed["events_inserted"] == POST_BACKUP_WRITES + NEW_FORMAT_WRITES, replayed.inspect)
          migration = Migration.new(runner: @runner, service_database: @recovered_database, workdir: @workdir)
          outcome = migration.call(injected: false)
          step.assert("recovery-migration", outcome.exit_code.zero? && migration.applied_cleanly?(journal_acknowledged),
                      outcome.stderr.slice(0, 200))
          tags = replay_tags
          step.assert("recovery-tags", tags == NEW_FORMAT_WRITES, tags.to_s)
          canary = @probes.v2_canary(@recovered_database)
          step.assert("recovery-canary-green", canary["passed"], canary.inspect)
          recovered_digest = v2_digest(@recovered_database)
          step.assert("recovery-digest-equals-failed-generation", recovered_digest == @live_digest,
                      { recovered: recovered_digest, live: @live_digest }.inspect)
          lost = acknowledged_write_ids - present_write_ids(@recovered_database)
          step.assert("zero-acknowledged-write-loss", lost.empty?, lost.inspect)
          window = (Time.now.utc - @incident_started_at).round(3)
          @unavailability << { "phase" => "incident_recovery", "seconds" => window }
          step.assert("recovery-window-bounded", window < RECOVERY_WINDOW_MAX_S, window.to_s)
          @receipt["recovery"] = {
            "strategy" => "verified restore + journal replay + forward migration + canary",
            "adopted_volume" => @recovered_database, "failed_generation" => @service_database,
            "replay" => replayed, "duration_s" => window, "zero_acknowledged_write_loss" => true,
            "digest_matches_failed_generation" => recovered_digest == @live_digest,
            "unavailability_windows" => @unavailability
          }
          step.finish("ok")
        end
      end

      def invalid_rollback_blind_snapshot
        @receipt.open_step("invalid_rollback_blind_snapshot") do |step|
          create_database(@invalid_database)
          @runner.tool("pg_restore", [ "--dbname", @invalid_database, @backup.fetch("path") ])
          present = events_count(@invalid_database)
          missing = acknowledged_write_ids - present_write_ids(@invalid_database)
          step.assert("blind-snapshot-loses-writes", missing.size == POST_BACKUP_WRITES + NEW_FORMAT_WRITES,
                      missing.size.to_s)
          @receipt["invalid_rollback_rejections"]["blind_old_snapshot_restore"] = {
            "rejected" => true, "demonstrated" => true, "acknowledged_writes_present" => present,
            "missing_acknowledged_writes" => missing.size, "write_loss_would_be" => missing.size,
            "reason" => "restoring the old snapshot discards acknowledged writes beyond the zero-loss bound"
          }
          step.finish("rejected_as_required")
        end
      end

      def final_accounting
        @receipt.open_step("final_accounting") do |step|
          total = PRE_UPGRADE_WRITES + POST_BACKUP_WRITES + NEW_FORMAT_WRITES
          step.assert("adopted-volume-complete", events_count(@recovered_database) == total,
                      events_count(@recovered_database).to_s)
          step.assert("adopted-config-preserved", database_config(@recovered_database) == @captured_config,
                      database_config(@recovered_database).inspect)
          step.assert("adopted-canary-green", @probes.v2_canary(@recovered_database)["passed"], "canary must be green")
          @receipt["write_accounting"] = {
            "pre_upgrade_acknowledged" => PRE_UPGRADE_WRITES,
            "post_backup_pre_fence_acknowledged" => POST_BACKUP_WRITES,
            "new_format_acknowledged" => NEW_FORMAT_WRITES, "acknowledged_total" => total,
            "refused_during_fence_unacknowledged" => 1, "unacknowledged_pending" => pending_journal,
            "recovered_present" => present_write_ids(@recovered_database).size,
            "acknowledged_write_loss" => 0, "write_loss_bound" => 0
          }
          @receipt["custom_config"] = {
            "captured" => @captured_config,
            "preserved_on_adopted_volume" => database_config(@recovered_database) == @captured_config
          }
          fingerprint_after = fingerprint(@connection.protected_database)
          unchanged = fingerprint_after == @receipt["environment"]["operating_database"]["fingerprint_before"]
          step.assert("operating-database-unmutated", unchanged, fingerprint_after.inspect)
          @receipt["environment"]["operating_database"]["fingerprint_after"] = fingerprint_after
          @receipt["environment"]["operating_database"]["mutated"] = !unchanged
          targets = @runner.database_targets.uniq
          allowed = @fixture_databases + [ @connection.maintenance_database, @connection.protected_database ]
          step.assert("write-targets-bounded", (targets - allowed).empty?, targets.inspect)
          step.finish("ok")
        end
      end

      def cleanup
        @receipt.open_step("cleanup") do |step|
          dropped = @fixture_databases.map { |db| drop_database(db) ? db : nil }.compact
          work_files = [ "q6287_#{@options.tag}_backup.pgdump", "replay_events.sql", "replay_tags.sql",
                        "migration_v1_v2.sql" ].map { |name| File.join(@workdir, name) }
          FileUtils.rm_f(work_files)
          pattern = "q6287_#{@options.tag}\\_%"
          leftover = @runner.query(@connection.maintenance_database,
                                   "SELECT datname FROM pg_database WHERE datname LIKE '#{pattern}'")
                         .lines.map(&:strip).reject(&:empty?)
          step.assert("no-leftover-databases", leftover.empty?, leftover.inspect)
          after_list = database_list
          before_list = @receipt["environment"]["operating_database"]["database_list_before"]
          step.assert("database-list-preserved", (before_list - after_list).empty?,
                      { removed: before_list - after_list, added: after_list - before_list }.inspect)
          @receipt["cleanup"] = {
            "databases_dropped" => dropped, "leftover_databases" => leftover,
            "backup_and_work_files_removed" => !File.exist?(@backup.fetch("path"))
          }
          step.finish("ok")
        end
      end

      def write_batch(kind, count)
        Array.new(count) do |index|
          write_id = SecureRandom.uuid
          payload = sample_payload(kind == :post_upgrade ? "post-upgrade" : "pre-upgrade", index)
          payload = payload.merge("format" => "v2") if kind == :post_upgrade
          outcome = @writer.write(write_id: write_id, kind: kind.to_s,
                                   payload: JSON.generate(payload), wrote_at: write_timestamp)
          raise Error, "write refused outside fence: #{outcome}" unless outcome == :acknowledged

          write_id
        end
      end

      def sample_payload(kind, index)
        { "kind" => kind, "seq" => index + 1, "data" => "q6287-#{kind}-#{SecureRandom.hex(6)}" }
      end

      def write_timestamp
        Time.now.utc.strftime("%Y-%m-%d %H:%M:%S.%6N+00")
      end

      def fence(on:)
        value = on ? "on" : "off"
        @runner.exec(@connection.maintenance_database,
                     "ALTER DATABASE #{@service_database} SET default_transaction_read_only TO #{value}")
      end

      def journal_acknowledged
        Integer(@runner.scalar(@journal_database,
                               "SELECT count(*) FROM write_journal WHERE journal_state = 'acknowledged'"))
      end

      def pending_journal
        Integer(@runner.scalar(@journal_database,
                               "SELECT count(*) FROM write_journal WHERE journal_state <> 'acknowledged'"))
      end

      def journal_counts
        @runner.query(@journal_database,
                      "SELECT journal_state, count(*) FROM write_journal GROUP BY journal_state").strip
      end

      def events_count(db = @service_database)
        Integer(@runner.scalar(db, "SELECT count(*) FROM events"))
      end

      def acknowledged_write_ids
        rows = @runner.query(@journal_database,
                             "SELECT write_id FROM write_journal WHERE journal_state = 'acknowledged' ORDER BY journaled_at")
        rows.lines.map(&:strip).reject(&:empty?)
      end

      def present_write_ids(db)
        rows = @runner.query(db, "SELECT write_id FROM events ORDER BY write_id")
        rows.lines.map(&:strip).reject(&:empty?)
      end

      def table_digests(db)
        {
          "events" =>
            @runner.digest(db, "COPY (SELECT write_id, payload, created_at FROM events ORDER BY write_id) TO STDOUT"),
          "service_config" =>
            @runner.digest(db, "COPY (SELECT key, value FROM service_config ORDER BY key) TO STDOUT")
        }
      end

      def v2_digest(db)
        {
          "events" =>
            @runner.digest(db,
                           "COPY (SELECT write_id, payload, created_at, format_version FROM events ORDER BY write_id) TO STDOUT"),
          "event_tags" =>
            @runner.digest(db,
                           "COPY (SELECT write_id, tag, created_at FROM event_tags ORDER BY write_id, tag) TO STDOUT")
        }
      end

      def build_migration
        Migration.new(runner: @runner, service_database: @service_database, workdir: @workdir)
      end

      def replay_events
        rows = journal_rows
        sql = +"BEGIN;\n"
        rows.each do |row|
          sql << "INSERT INTO events (write_id, payload, created_at) " \
                 "VALUES ('#{row[:write_id]}', '#{row[:payload]}'::jsonb, '#{row[:journaled_at]}') " \
                 "ON CONFLICT (write_id) DO NOTHING;\n"
        end
        sql << "COMMIT;"
        File.write(File.join(@workdir, "replay_events.sql"), sql)
        result = @runner.file(@recovered_database, File.join(@workdir, "replay_events.sql"))
        raise Error, "event replay failed: #{result.stderr.slice(0, 200)}" unless result.exit_code.zero?

        {
          "journal_rows" => rows.size,
          "events_inserted" => events_count(@recovered_database) - PRE_UPGRADE_WRITES,
          "events_conflict_skipped" => PRE_UPGRADE_WRITES
        }
      end

      def replay_tags
        rows = journal_rows.select { |row| row[:write_kind] == "post_upgrade" }
        sql = +"BEGIN;\n"
        rows.each do |row|
          sql << "INSERT INTO event_tags (write_id, tag, created_at) " \
                 "VALUES ('#{row[:write_id]}', 'new-format', '#{row[:journaled_at]}') " \
                 "ON CONFLICT (write_id, tag) DO NOTHING;\n"
        end
        sql << "COMMIT;"
        File.write(File.join(@workdir, "replay_tags.sql"), sql)
        result = @runner.file(@recovered_database, File.join(@workdir, "replay_tags.sql"))
        raise Error, "tag replay failed: #{result.stderr.slice(0, 200)}" unless result.exit_code.zero?

        Integer(@runner.scalar(@recovered_database, "SELECT count(*) FROM event_tags"))
      end

      def journal_rows
        query = "SELECT write_id, write_kind, payload::text, " \
                "to_char(journaled_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US+00') " \
                "FROM write_journal WHERE journal_state = 'acknowledged' ORDER BY journaled_at"
        @runner.query(@journal_database, query).lines.map(&:strip).reject(&:empty?).map do |line|
          write_id, write_kind, payload, journaled_at = line.split("|", 4)
          { write_id: write_id, write_kind: write_kind, payload: payload, journaled_at: journaled_at }
        end
      end

      def create_database(db)
        @runner.exec(@connection.maintenance_database, "CREATE DATABASE \"#{db}\" CONNECTION LIMIT #{CONNECTION_LIMIT}")
      end

      def drop_database(db)
        @runner.exec(@connection.maintenance_database, "DROP DATABASE IF EXISTS \"#{db}\" WITH (FORCE)").exit_code.zero?
      end

      def database_config(db)
        query = "SELECT unnest(s.setconfig) FROM pg_db_role_setting s JOIN pg_database d " \
                "ON d.oid = s.setdatabase WHERE d.datname = '#{db}'"
        @runner.query(@connection.maintenance_database, query).lines.map(&:strip).reject(&:empty?).sort
      end

      def reapply_config(db)
        @captured_config.each do |entry|
          key, value = entry.split("=", 2)
          @runner.exec(@connection.maintenance_database, "ALTER DATABASE \"#{db}\" SET #{key} TO '#{value}'")
        end
      end

      def fingerprint(db)
        {
          "size_bytes" => Integer(@runner.scalar(db, "SELECT pg_database_size(current_database())")),
          "user_tables" => Integer(@runner.scalar(db, "SELECT count(*) FROM pg_stat_user_tables"))
        }
      end

      def database_list
        @runner.query(@connection.maintenance_database, "SELECT datname FROM pg_database ORDER BY datname")
               .lines.map(&:strip).reject(&:empty?)
      end

      def server_identity
        settings = @runner.query(@connection.maintenance_database,
                                 "SELECT name || '=' || setting FROM pg_settings WHERE name IN " \
                                 "('server_version','server_version_num','server_encoding','data_checksums'," \
                                 "'wal_level','max_connections','shared_buffers')")
                          .lines.map(&:strip).reject(&:empty?).sort
        { "version" => @runner.scalar(@connection.maintenance_database, "SELECT version()"), "settings" => settings }
      end

      def client_identity
        %w[psql pg_dump pg_restore].to_h do |tool|
          [ tool, @runner.tool(tool, [ "--version" ], skip_connection_args: true).stdout.strip ]
        end
      end

      def runner_identity
        { "ruby" => RUBY_VERSION, "platform" => RUBY_PLATFORM, "git_head" => git_head, "git_worktree_dirty" => git_dirty? }
      end

      def git_head
        out, status = Open3.capture2("git", "-C", repo_root, "rev-parse", "HEAD")
        status.success? ? out.strip : "unknown"
      end

      def git_dirty?
        out, status = Open3.capture2("git", "-C", repo_root, "status", "--porcelain")
        return nil unless status.success?

        !out.strip.empty?
      end

      def repo_root
        File.expand_path("../..", __FILE__)
      end

      def resource_limits
        {
          "fixture_connection_limit" => CONNECTION_LIMIT,
          "statement_timeout_ms" => STATEMENT_TIMEOUT_MS,
          "lock_timeout_ms" => LOCK_TIMEOUT_MS,
          "idle_in_transaction_session_timeout_ms" => IDLE_TX_TIMEOUT_MS,
          "command_wall_clock_timeout_s" => COMMAND_TIMEOUT_S,
          "dump_max_bytes" => DUMP_MAX_BYTES,
          "recovery_window_max_s" => RECOVERY_WINDOW_MAX_S,
          "bounded_write_counts" => {
            "pre_upgrade" => PRE_UPGRADE_WRITES, "post_backup_pre_fence" => POST_BACKUP_WRITES,
            "new_format" => NEW_FORMAT_WRITES
          }
        }
      end

      def coverage_claim
        {
          "qualified_transition" =>
            "Isolated same-major PostgreSQL 16 logical transition (pg_dump custom format + verified " \
            "pg_restore + journal-first acknowledged-write replay + transactional data-format migration) " \
            "on disposable per-run databases of the provided PostgreSQL service",
          "uncovered" => [
            "major-version upgrades (pg_upgrade or catalog migrations)",
            "physical standby promotion, WAL replay or streaming replication as the recovery mechanism",
            "container image rollout or runtime restart of an operating service",
            "concurrent multi-writer workloads, connection-pool cutover and drain fences",
            "Redis, Memcached, Elasticsearch, Temporal, Qdrant or any non-PostgreSQL service",
            "operating-database or production deployment transitions"
          ],
          "claim_rule" => "capability claims must name qualified coverage and keep missing discovery, " \
                          "migration or recovery capability visible (UPGRADE-038)"
        }
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  exit CoordinatedUpgrades::PgRecoveryRecipe.run(ARGV)
end
