# frozen_string_literal: true

require_relative "../rspec_impact"

module Paid
  module RspecImpact
    module_function

    # @spec TEST-SUITE-031
    def export(root:, index:, report:, output:, context: ENV)
      require "crystalball/ci"
      data = read_json(report)
      check(data.fetch("summary").fetch("failure_count").zero? && data.fetch("summary").fetch("errors_outside_of_examples_count").zero?, "failed_collection")
      sha = revision(context.fetch("GITHUB_SHA"))
      check(git(root, "rev-parse", "HEAD").strip == sha, "source_mismatch")
      policy = Policy.new(read_json(File.join(root, POLICY_PATH)))
      check(policy.enabled? && ENV["RSPEC_IMPACT_DISABLED"] != "1", "disabled")
      scope = inventory(root, sha)
      files = RspecShards.select(root: root, count: SHARDS, index: index)
      collection = { source_sha: sha, recipe: recipe(root, sha), collection_id: "#{context.fetch('GITHUB_RUN_ID')}:#{context.fetch('GITHUB_RUN_ATTEMPT')}",
        shard_index: index, shard_count: SHARDS, expected_spec_files: scope,
        passed_example_ids: data.fetch("examples").select { |example| example.fetch("status") == "passed" }.map { |example| example.fetch("id") } }
      map = Crystalball::MapStorage::YAMLStorage.load(Pathname(File.join(root, "tmp/rspec-impact-raw-#{index}.yml")))
      Crystalball::CI::MapArtifact.write(path: output, map: map, collection: collection, executed_spec_files: files)
    end
  end
end
