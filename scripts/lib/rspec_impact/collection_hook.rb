# frozen_string_literal: true

# The existing runner loads this after spec_helper has started SimpleCov.
require_relative "../rspec_impact" if ENV["RSPEC_IMPACT_COLLECT"] == "true"

# @spec TEST-SUITE-041
if ENV["RSPEC_IMPACT_COLLECT"] == "true" && !Paid::RspecImpact.disabled?
  begin
    policy = Paid::RspecImpact::Policy.new(Paid::RspecImpact.read_json(Paid::RspecImpact::POLICY_PATH))
    if policy.enabled? && defined?(Coverage) && Coverage.running?
      FileUtils.mkdir_p("tmp")
      require "crystalball"
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      collector = Crystalball::MapGenerator::CallStrategy.new
      Crystalball::MapGenerator.start! do |config|
        config.map_storage_path = File.join(Dir.pwd, "tmp/rspec-impact-raw-#{Integer(ENV.fetch('RSPEC_SHARD_INDEX'))}.yml")
        config.compact_map = false
        config.register collector
      end
      at_exit do
        Paid::RspecImpact.write_json("tmp/rspec-impact-collection-#{ENV.fetch('RSPEC_SHARD_INDEX')}.json",
          { "instrumented_suite_seconds" => Process.clock_gettime(Process::CLOCK_MONOTONIC) - started,
           "collection_enabled" => true, "collector" => collector.class.name, "overhead_seconds" => nil })
      rescue StandardError
        warn "Test impact collection timing unavailable."
      end
    end
  rescue StandardError
    warn "Test impact collection unavailable; normal RSpec remains required."
  end
end
