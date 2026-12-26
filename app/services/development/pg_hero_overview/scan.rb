# frozen_string_literal: true

module Development
  module PgHeroOverview
    # Orchestrates one overview scan: collect findings, update persisted
    # observation state, then file/update/close GitHub issues through the
    # shared filer. The scheduled job and the manual rake entry point both
    # run this class, so verification always exercises the same path.
    #
    # @spec RAILS-CONTROL-PLANE-025 RAILS-CONTROL-PLANE-026 RAILS-CONTROL-PLANE-027
    #   RAILS-CONTROL-PLANE-028 RAILS-CONTROL-PLANE-029
    class Scan
      ADVISORY_LOCK_SQL = "SELECT pg_advisory_lock(hashtextextended($1, 0))".freeze
      ADVISORY_UNLOCK_SQL = "SELECT pg_advisory_unlock(hashtextextended($1, 0))".freeze
      PUBLICATION_BUDGET = 240

      Result = Data.define(:skipped, :created, :updated, :reopened, :closed, :deferred,
        :deferred_keys, :incomplete_categories, :findings, :planning_error, :repair_plans, :dry_run, :assessed_keys, :pending_repairs, :publication_only) do
        def initialize(planning_error: nil, repair_plans: [], dry_run: false, assessed_keys: [], pending_repairs: 0, publication_only: false, **attributes)
          super(**attributes, planning_error: planning_error, repair_plans: repair_plans, dry_run: dry_run, assessed_keys: assessed_keys, pending_repairs: pending_repairs, publication_only: publication_only)
        end
        def self.skipped_result
          new(skipped: true, created: 0, updated: 0, reopened: 0, closed: 0, deferred: 0,
            deferred_keys: [], incomplete_categories: [], findings: 0)
        end

        def self.from_filing(collection, filing)
          new(skipped: false, created: filing.created, updated: filing.updated,
            reopened: filing.reopened, closed: filing.closed, deferred: filing.deferred,
            deferred_keys: filing.deferred_keys,
            incomplete_categories: collection.incomplete_categories, findings: collection.findings.size, planning_error: filing.planning_error, repair_plans: filing.repair_plans, assessed_keys: filing.assessed_keys, pending_repairs: filing.pending_repairs)
        end

        def skipped? = skipped

        def complete? = !publication_only && incomplete_categories.empty? && planning_error.nil? && pending_repairs.zero?
      end

      def initialize(project:, client: nil, environment: Rails.env, database: nil,
        collector: nil, dashboard_base_url: nil, dry_run: false, now: -> { Time.current })
        @dry_run = dry_run
        @project = project
        @environment = environment.to_s
        @database = database
        @collector = collector
        @dashboard_base_url = dashboard_base_url
        @now = now
        resolved_client = client || project.client
        @client = quiet_client(resolved_client) || resolved_client
      end

      # @spec RAILS-CONTROL-PLANE-042
      def call(publication_only: false)
        return Result.skipped_result unless @environment == "development"

        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        # perform_now bypasses GoodJob concurrency controls. Serialize scans
        # without blocking project updates during network calls and inference.
        result = nil
        @project.class.connection_pool.with_connection do |connection|
          acquired = false
          begin
            scan_lock(connection, ADVISORY_LOCK_SQL)
            acquired = true
            @project.lock!(false)
            if @dry_run
              @project.class.transaction(requires_new: true) do
                result = scan(started_at: started_at, publication_only: publication_only).with(dry_run: true)
                raise ActiveRecord::Rollback
              end
            else
              result = scan(started_at: started_at, publication_only: publication_only)
            end
          ensure
            if acquired
              release_scan_lock(connection)
            else
              # Acquisition may have succeeded before its response was interrupted.
              connection.disconnect!
            end
          end
        end
        result
      end

      private

      # @spec RAILS-CONTROL-PLANE-026 RAILS-CONTROL-PLANE-039
      def scan_lock(connection, sql)
        key = ActiveRecord::Relation::QueryAttribute.new("lock_name", "pghero_overview_scan:#{@project.id}", ActiveRecord::Type::String.new)
        connection.exec_query(sql, "PgHero overview scan lock", [ key ])
      end

      def release_scan_lock(connection)
        scan_lock(connection, ADVISORY_UNLOCK_SQL)
      rescue StandardError
        connection.disconnect!
        raise
      end

      def scan(started_at:, publication_only: false)
        # The filer needs a working GitHub client; a silent nil here would
        # turn "cannot file" into an apparent all-clear scan.
        raise ArgumentError, "No GitHub client for project #{@project.full_name}" if @client.nil?

        filer = IssueFiler.new(project: @project, client: @client,
          dashboard_base_url: @dashboard_base_url, now: @now, dry_run: @dry_run,
          publication_deadline: started_at + PUBLICATION_BUDGET)
        if publication_only
          filing = filer.resume
          collection = Collect::Result.new(findings: [], coverage: {})
          return Result.from_filing(collection, filing).with(publication_only: true).tap { |result| log_scan(result, duration_ms: elapsed_ms(started_at)) }
        end
        collection = collector.call
        state_store = StateStore.new(project: @project, now: @now)
        rows = @project.class.transaction do
          recorded = state_store.record(collection.findings)
          state_store.reset_unobserved(recorded)
          recorded
        end
        actionable = collection.findings.select do |finding|
          !finding.persistence_required || rows[finding.key].consecutive_observations >= Policy::PERSISTENCE_ROUNDS
        end
        filing = filer.sync(
            observed_findings: collection.findings,
            actionable_findings: actionable,
            rows: rows,
            collected_categories: collection.coverage.select { |_, status| status == :collected }.keys.to_set,
            recovery_samples: collection.recovery_samples)

        result = Result.from_filing(collection, filing).with(dry_run: @dry_run)
        log_scan(result, duration_ms: elapsed_ms(started_at))
        result
      end

      def collector
        @collector ||= Collect.new(environment: @environment, database: @database, now: @now)
      end

      # Respect quiet mode exactly like the other self-repo filers: comment
      # notifications are suppressed; body updates and lifecycle transitions
      # still happen.
      def quiet_client(client)
        return nil unless client && @project.respond_to?(:quiet_mode?) && @project.quiet_mode?

        GithubClient::CommentSuppressing.new(client)
      end

      def log_scan(result, duration_ms:)
        completed = result.publication_only ? result.pending_repairs.zero? : result.complete?
        phase = result.publication_only ? "publication" : "scan"
        level = completed ? :info : :warn
        Rails.logger.public_send(level,
          message: "pghero_overview.#{phase}_#{completed ? 'completed' : 'incomplete'}",
          project_id: @project.id,
          findings: result.findings,
          created: result.created,
          updated: result.updated,
          reopened: result.reopened,
          closed: result.closed,
          deferred: result.deferred,
          assessed: result.assessed_keys.size,
          dry_run: result.dry_run,
          planning_error: result.planning_error,
          pending_repairs: result.pending_repairs,
          publication_only: result.publication_only,
          incomplete_categories: result.incomplete_categories,
          duration_ms: duration_ms)
      end

      def elapsed_ms(started_at)
        ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000).round
      end
    end
  end
end
