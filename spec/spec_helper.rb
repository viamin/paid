# frozen_string_literal: true

# @spec QUALITY-LOOPS-013
if ENV["AGENT_RUN_ID"].to_s != ""
  require_relative "../lib/paid/agent_test_scope"
  suite_files = Dir.glob(File.expand_path("**/*_spec.rb", __dir__))
  check_agent_scope = lambda do |**example_counts|
    Paid::AgentTestScope.check!(agent_run_id: ENV["AGENT_RUN_ID"],
      selected_files: RSpec.configuration.files_to_run,
      suite_files: suite_files, **example_counts)
  end

  # Mutant loads examples before selecting them; CLI example filters likewise
  # need loaded examples before their execution scope can be checked.
  unless defined?(::Mutant) || RSpec.configuration.only_failures? || !RSpec.configuration.inclusion_filter.empty?
    check_agent_scope.call
  end

  RSpec.configure do |config|
    config.before(:suite) do
      check_agent_scope.call(selected_example_count: RSpec.world.example_count,
        total_example_count: RSpec.world.all_examples.length)
    end
  end
end

unless defined?(SpecRunMode)
  module SpecRunMode
    module_function

    def focused?
      scoped_args = ARGV.reject { |arg| arg == "--" }
      return true if scoped_args.intersect?(%w[--only-failures --next-failure -e --example])

      scoped_args.any? { |arg| spec_target?(arg) }
    end

    def spec_target?(arg)
      arg.match?(%r{\A(?:\./)?(?:spec|\.ephemeral-tests)/.+(?:\.rb)?(?::\d+(?::\d+)?)?\z})
    end
  end
end

require_relative "support/spec_coverage_decision"

coverage_enabled = SpecCoverageDecision.call(env: ENV, mutant_defined: defined?(::Mutant))

# Keep framework code outside collection's coverage session. Application startup
# must remain under SimpleCov.
# @spec TEST-SUITE-040
if SpecCoverageDecision.preload_frameworks?(env: ENV, coverage_enabled: coverage_enabled)
  ENV["RAILS_ENV"] ||= "test"
  require "rails"
  {
    "active_record" => "ActiveRecord::Base",
    "action_controller" => "ActionController::Base",
    "action_view" => "ActionView::Base",
    "active_job" => "ActiveJob::Base",
    "action_mailer" => "ActionMailer::Base",
    "action_cable" => "ActionCable::Connection::Base"
  }.each do |library, base_class|
    require library
    Object.const_get(base_class)
  end
end

if coverage_enabled
  require "simplecov"
  SimpleCov.start "rails" do
    # CI shards may legitimately approach the one-hour job timeout. Keep their
    # own result current through finalization so the required raw artifact is
    # not discarded by SimpleCov's ten-minute default merge window.
    # @spec TEST-SUITE-004 @spec TEST-SUITE-005
    merge_timeout 2 * 60 * 60
    # @spec TEST-SUITE-005
    minimum_coverage 80 unless SpecRunMode.focused? || ENV.key?("RSPEC_SHARD_INDEX")
    if ENV.key?("RSPEC_SHARD_INDEX")
      command_name "RSpec shard #{Integer(ENV.fetch('RSPEC_SHARD_INDEX')) + 1}/#{Integer(ENV.fetch('RSPEC_SHARD_COUNT'))}"
      self.formatters = []
    end
    skip "/spec/"
    skip "/config/"
    skip "/vendor/"
  end
end

require "test_prof"

TestProf.configure do |config|
  config.output_dir = "tmp/test_prof"
  config.timestamps = true
end

module Warning
  APP_WARNING_PATHS = %w[app config lib spec].map do |path|
    File.expand_path(path, File.expand_path("..", __dir__))
  end.freeze
  private_constant :APP_WARNING_PATHS

  GEM_WARNING_PATHS ||= (
    Gem.path + [ Gem.default_dir, Gem.user_dir ]
  ).flat_map do |path|
    [ File.join(path, "gems"), File.join(path, "bundler", "gems") ]
  end.map { |path| File.expand_path(path) }
    .uniq
    .freeze
  private_constant :GEM_WARNING_PATHS

  class << self
    unless method_defined?(:warn_without_gem_noise)
      alias_method :warn_without_gem_noise, :warn

      def warn(message, category: nil, **kwargs)
        return if gem_warning?(message)

        warn_without_gem_noise(message, category: category, **kwargs)
      end

      private

      def gem_warning?(message)
        paths = warning_paths(message)
        return false if paths.empty?
        return false if app_warning?(paths)

        paths.any? do |source_path|
          GEM_WARNING_PATHS.any? { |path| source_path.start_with?("#{path}/") }
        end
      end

      def app_warning?(paths)
        paths.any? do |source_path|
          APP_WARNING_PATHS.any? { |path| source_path.start_with?("#{path}/") }
        end
      end

      def warning_paths(message)
        warning_line = message.lines.first.to_s
        warning_line.scan(%r{/(?:[^:\s]|:(?!\d))+}).map { |path| File.expand_path(path) }.uniq
      end
    end
  end
end

RSpec.configure do |config|
  config.example_status_persistence_file_path = "spec/.examples.txt"

  if ENV["GITHUB_ACTIONS"] == "true"
    require "rspec/github"
    config.add_formatter RSpec::Github::Formatter
  end

  # rspec-expectations config goes here.
  config.expect_with :rspec do |expectations|
    # This option will default to `true` in RSpec 4.
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end

  # rspec-mocks config goes here.
  config.mock_with :rspec do |mocks|
    # Prevents you from mocking or stubbing a method that does not exist on
    # a real object.
    mocks.verify_partial_doubles = true
  end

  # This option will default to `:apply_to_host_groups` in RSpec 4.
  config.shared_context_metadata_behavior = :apply_to_host_groups

  # Limits the available syntax to the non-monkey patched syntax.
  config.disable_monkey_patching!

  # This setting enables warnings.
  config.warnings = true

  # Print the 10 slowest examples at the end of the spec run.
  config.profile_examples = 10 if config.files_to_run.one?

  # Run specs in random order to surface order dependencies.
  config.order = :random

  # Seed global randomization in this process using the `--seed` CLI option.
  Kernel.srand config.seed
end
