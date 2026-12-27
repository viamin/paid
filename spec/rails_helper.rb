# frozen_string_literal: true

# This file is copied to spec/ when you run 'rails generate rspec:install'
require "spec_helper"
ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"

# Prevent database truncation if the environment is production
abort("The Rails environment is running in production mode!") if Rails.env.production?
require "fixture_kit/rspec"
require "rspec/rails"
require "test_prof/recipes/rspec/factory_default"

ActiveRecord.verify_foreign_keys_for_fixtures = false

module SpecDatabaseAvailability
  module_function

  def unavailable?(error)
    error.is_a?(ActiveRecord::ConnectionNotEstablished) ||
      error.is_a?(ActiveRecord::NoDatabaseError)
  end
end

# Add additional requires below this line. Rails is not loaded until this point!

# Requires supporting ruby files with custom matchers and macros, etc,
# in spec/support/ and its subdirectories. Files matching `spec/**/*_spec.rb` are
# run as spec files by default.
Dir[Rails.root.join("spec/support/**/*.rb")].each { |f| require f }

# Checks for pending migrations and applies them before tests are run.
# If you are not using ActiveRecord, you can remove these lines.
database_available = begin
  ActiveRecord::Migration.maintain_test_schema!
  true
rescue ActiveRecord::PendingMigrationError => e
  abort e.to_s.strip
rescue StandardError => e
  if SpecDatabaseAvailability.unavailable?(e) && ENV["ALLOW_DBLESS_SPECS"] == "true"
    warn "[WARN] #{e.class} during test schema maintenance: #{e.message}. " \
         "Continuing because ALLOW_DBLESS_SPECS=true; transactional fixtures will be disabled."
    false
  elsif SpecDatabaseAvailability.unavailable?(e)
    abort <<~MSG
      #{e.class} while preparing the test database.
      This usually means your test database is misconfigured or unavailable.

      The test suite is configured to fail fast in this situation to avoid misleading
      green runs when the database is down.

      If you intentionally want to run specs without a database (for example, tests
      that only use mocks), set ALLOW_DBLESS_SPECS=true in the environment.
    MSG
  else
    raise
  end
end

RSpec.configure do |config|
  if ENV["CI"].present? || ENV["GITHUB_ACTIONS"].present?
    config.filter_run_excluding local_only: true
  end

  # Remove this line if you're not using ActiveRecord or ActiveRecord fixtures
  config.fixture_paths = [ Rails.root.join("spec/fixtures") ]

  # If you're not using ActiveRecord, or you'd prefer not to run each of your
  # examples within a transaction, remove the following line or assign false
  # instead of true.
  config.use_transactional_fixtures = database_available

  # You can uncomment this line to turn off ActiveRecord support entirely.
  # config.use_active_record = false

  # RSpec Rails can automatically mix in different behaviours to your tests
  # based on their file location, for example enabling you to call `get` and
  # `post` in specs under `spec/controllers`.
  config.infer_spec_type_from_file_location!

  # Filter lines from Rails gems in backtraces.
  config.filter_rails_from_backtrace!
  # arbitrary gems may also be filtered via:
  # config.filter_gems_from_backtrace("gem name")

  # Include Devise test helpers
  config.include Devise::Test::IntegrationHelpers, type: :request

  # Include ActiveSupport time helpers (freeze_time, travel_to, etc.)
  config.include ActiveSupport::Testing::TimeHelpers

  # Reset both legacy provider and new runner support registries between tests.
  # Phase 1 keeps provider-backed specs and code paths alive, so clearing only
  # RunnerSupport leaves order-dependent memoized state behind for ProviderSupport.
  config.after do
    ProviderSupport.reset_supported_provider_keys!
    RunnerSupport.reset_supported_runner_keys!
    # The label-trust events cache is process-global with a TTL; transaction
    # rollbacks recycle record ids, so a stale entry from a prior example
    # could satisfy (or fail) a trust check in the next one.
    Automation::LabelPolicy.clear_label_event_cache!
    # The ActiveJob TestAdapter accumulates enqueued/performed jobs across the
    # whole run (it is process-global and never auto-cleared). Specs that assert
    # against the global queue (e.g. expect(...).not_to include(SomeJob)) flake
    # under random seeds where a prior spec left jobs behind. Clear both arrays
    # after every example so no spec can pollute another.
    # Job classes can cache an adapter override, so reset the shared dispatcher
    # before the next example checks its test-adapter deliveries. Clear the
    # adapter the dispatcher held as well: a group hook that swapped the shared
    # adapter leaves its deliveries on the adapter it replaced.
    # @spec TEST-SUITE-064
    adapter = ActiveJob::Base.queue_adapter
    dispatcher_adapter = ProcessRunQueueJob.queue_adapter
    ProcessRunQueueJob.queue_adapter = adapter
    [ adapter, dispatcher_adapter ].uniq.each do |queue_adapter|
      next unless queue_adapter.respond_to?(:enqueued_jobs)

      queue_adapter.enqueued_jobs.clear
      queue_adapter.performed_jobs.clear
    end
  end

  config.filter_run_excluding :runner_smoke unless ENV["RUN_RUNNER_SMOKE"] == "true"
  config.filter_run_excluding :provider_smoke unless ENV["RUN_PROVIDER_SMOKE"] == "true"
  config.filter_run_excluding :chat_e2e unless ENV["RUN_CHAT_E2E"] == "true"

  config.around(:each, :provider_smoke) do |example|
    WebMock.allow_net_connect!
    example.run
  ensure
    WebMock.disable_net_connect!(allow_localhost: true)
  end

  config.around(:each, :chat_e2e) do |example|
    WebMock.allow_net_connect!
    example.run
  ensure
    WebMock.disable_net_connect!(allow_localhost: true)
  end

  config.around do |example|
    # A group hook can restore the shared queue adapter after this suite's
    # per-example cleanup ran, which leaves the dispatcher pinned to the adapter
    # it replaced. Align the dispatcher with the shared adapter before the
    # example runs, and before any group hook installs its own adapter override.
    # @spec TEST-SUITE-064
    QueueDispatcherAdapter.align!

    run_example = proc do
      if database_available && !example.metadata[:tenant_isolation] && !example.metadata[:no_db]
        TenantContext.with_system_access { example.run }
      else
        example.run
      end
    end

    if ENV["PROSOPITE"] == "true"
      Prosopite.scan { run_example.call }
    else
      run_example.call
    end
  ensure
    next unless database_available && !example.metadata[:no_db]

    begin
      # CI uses a non-superuser role, so pooled connections must return to the
      # explicit system-access baseline after every example. Leaving the
      # session cleared lets the next example inherit RLS filtering before its
      # own context wrapper runs.
      # @spec POSTGRESQL-PERSISTENCE-002
      TenantContext.apply_system_access!
    rescue ActiveRecord::StatementInvalid => error
      raise unless error.cause.is_a?(PG::InFailedSqlTransaction)
    end
  end

  # When running without a database (ALLOW_DBLESS_SPECS=true), automatically skip
  # examples that need a database connection. This lets the non-DB specs run and
  # report results while DB-dependent specs are marked as pending.
  unless database_available
    config.before do |example|
      # Only run specs under spec/lib/ or those tagged :no_db which don't need
      # a database. All other specs are skipped to avoid connection errors.
      spec_file = example.metadata[:file_path].to_s
      lib_spec = spec_file.start_with?("./spec/lib/", "spec/lib/")
      next if example.metadata[:no_db]
      next if lib_spec && !example.metadata[:db]

      skip "Database not available (ALLOW_DBLESS_SPECS=true)"
    end
  end
end
