# frozen_string_literal: true

require "json"
require "timeout"

# @spec REVIEW-VERIFY-007 REVIEW-PR-002
raise "Canary requires the isolated test database" unless Rails.env.test? &&
  ActiveRecord::Base.connection.current_database.start_with?("paid_test")

repo = "viamin/paid"
number = 5707
expected_head = "bc0a91e2d3ddb2dff008ffcbb20b0e90a467b86e"
expected_paths = %w[
  db/migrate/20261127205044_remove_redundant_index_for_pg_hero5541.rb
  db/schema.rb
  spec/migrations/remove_redundant_index_for_pg_hero5541_spec.rb
].sort
client = GithubClient.new(token: ENV.fetch("GITHUB_TOKEN"))
result = nil

Timeout.timeout(90) do
  snapshot = client.pull_request(repo, number)
  2.times do |attempt|
    refs = client.pull_request_ref_oids(repo, number)
    raise "Canary head changed; revalidate its source" unless refs[:head] == expected_head

    begin
      files = client.detailed_pull_request_files(repo, number, max_files: 100,
        base_sha: refs.fetch(:base), head_sha: refs.fetch(:head))
      raise GithubClient::ComparisonMovedError, "Comparison moved after retrieval" unless
        client.pull_request_ref_oids(repo, number) == refs
    rescue GithubClient::ComparisonMovedError
      raise if attempt == 1

      next
    end

    paths = files.map { |file| file.fetch(:filename) }.sort
    raise "Incomplete or unexpected live feature scope" unless paths == expected_paths

    result = {
      source: "cedf999cdbfe5d549edc126480663534226916d0",
      repository: repo, pr: number, refs: refs, paths: paths, max_files: 100,
      snapshot_base: snapshot.base.sha, snapshot_file_count: snapshot.changed_files,
      native_client: "GithubClient#detailed_pull_request_files",
      immutable_comparison_complete: true, refs_unchanged_after_read: true,
      external_writes: false, operating_worker_adoption: false
    }
    break
  end
end
raise "No stable complete comparison" unless result

File.write(Rails.root.join("tmp/test_prof/pr5707-current-comparison.json"), JSON.pretty_generate(result))
puts JSON.generate(result)
