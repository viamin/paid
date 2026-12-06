# frozen_string_literal: true

require "tmpdir"
require_relative "../rspec_impact"
require_relative "github"

module Paid
  module RspecImpact
    class Baseline
      MAX_CANDIDATES = 8
      MAX_SEARCH_BYTES = LIMIT

      def initialize(root:, client:, policy:, policy_sha:)
        @root, @client, @policy, @policy_sha = root, client, policy, policy_sha
        @repo = client.repo
        @branch = client.repository.fetch("default_branch")
      end

      def extract(artifact, entry, destination, directory, max_bytes: LIMIT)
        @archives ||= {}
        id = Integer(artifact.fetch("id"))
        archive = File.join(directory, "artifact-#{id}.zip")
        unless @archives[id] == archive
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @client.download(artifact, archive, max_bytes: max_bytes)
          @download_seconds = (@download_seconds || 0) + Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
          @download_bytes = (@download_bytes || 0) + File.size(archive)
          @archives[id] = archive
        end
        _out, _error, status = Open3.capture3("python3", "-I", File.join(__dir__, "archive.py"), archive, destination, entry)
        RspecImpact.check(status.success?, "invalid_archive")
      end

      # @spec TEST-SUITE-032 TEST-SUITE-033 TEST-SUITE-055
      def publish(sha:, directory:, publisher:)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        RspecImpact.check(%w[id run_attempt].all? { |key| publisher[key].is_a?(Integer) && publisher[key].positive? }, "invalid_publisher")
        RspecImpact.check(@policy.enabled? && !RspecImpact.disabled?, "disabled")
        validate_producer(sha)
        proof = verification(sha)
        ci = proof.find { |run| run.fetch("path") == ".github/workflows/ci.yml" }
        RspecImpact.check(ci, "full_workflow_unverified")
        FileUtils.mkdir_p(directory)
        artifacts = @client.artifacts(ci.fetch("id"))
        paths = SHARDS.times.map do |index|
          artifact = artifacts.select { |item| item["name"] == "rspec-shard-#{index}" }
          RspecImpact.check(artifact.one?, "incomplete_shards")
          destination = File.join(directory, "map-#{index}.json")
          extract(artifact.first, "tmp/rspec-impact-map-#{index}.json", destination, directory)
          destination
        end
        metadata = { "format_version" => 1, "repository" => @repo, "source_sha" => sha,
          "recipe" => RspecImpact.recipe(@root, sha), "collection_id" => "#{ci.fetch('id')}:#{ci.fetch('run_attempt')}",
          "verified_runs" => proof, "publisher" => publisher, "published_at" => Time.now.utc.iso8601,
          "map_sha256" => paths.map { |path| Digest::SHA256.file(path).hexdigest } }
        validate_maps(metadata, paths)
        validate_producer(sha)
        RspecImpact.check(verification(sha) == proof, "verification_changed")
        metadata["publication_preparation_seconds"] = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        metadata["producer_artifact_download_seconds"] = @download_seconds
        metadata["producer_artifact_download_bytes"] = @download_bytes
        @archives.to_h.each_value { |path| FileUtils.rm_f(path) }
        RspecImpact.write_json(File.join(directory, "manifest.json"), metadata)
        metadata
      end

      # @spec TEST-SUITE-032 TEST-SUITE-033 TEST-SUITE-035 TEST-SUITE-054
      def fetch(directory:, candidate: @policy_sha)
        require "crystalball/ci"
        skipped = []
        expected_recipe = RspecImpact.recipe(@root, @policy_sha)
        indexed = @client.baseline_artifacts.select { |item| item["name"] == "rspec-impact-baseline" && !item["expired"] }
        RspecImpact.check(indexed.any?, "baseline_unavailable")
        artifacts_by_run = indexed.group_by { |item| item.dig("workflow_run", "id") }
        publishers_by_id = @client.publishers.to_h { |run| [ run.fetch("id"), run ] }
        candidates = 0
        downloaded_before = @download_bytes || 0
        indexed.map { |item| item.dig("workflow_run", "id") }.uniq.each do |run_id|
          sha = nil
          run = publishers_by_id[run_id]
          next unless trusted_publisher?(run)

          matching = artifacts_by_run.fetch(run_id)

          candidates += 1
          RspecImpact.check(candidates <= MAX_CANDIDATES, "baseline_search_budget_exceeded")
          RspecImpact.check(matching.one?, "ambiguous_baseline")
          size = matching.first.fetch("size_in_bytes")
          RspecImpact.check(size.is_a?(Integer) && size.between?(1, LIMIT), "artifact_unavailable")
          remaining = MAX_SEARCH_BYTES - ((@download_bytes || 0) - downloaded_before)
          RspecImpact.check(remaining.positive? && size <= remaining, "baseline_search_budget_exceeded")
          FileUtils.mkdir_p(directory)
          extract(matching.first, "manifest.json", File.join(directory, "manifest.json"), directory, max_bytes: remaining)
          manifest = RspecImpact.read_json(File.join(directory, "manifest.json"))
          RspecImpact.check(manifest.fetch("format_version") == 1 && manifest.fetch("repository") == @repo, "invalid_baseline")
          RspecImpact.check(manifest.fetch("publisher") == run.slice("id", "run_attempt"), "publisher_attempt_changed")
          sha = RspecImpact.revision(manifest.fetch("source_sha"))
          ensure_commit(sha)
          reason = if manifest.fetch("recipe") != expected_recipe
            "incompatible_recipe"
          elsif !RspecImpact.ancestor?(@root, sha, candidate)
            "baseline_not_ancestor"
          end
          if reason
            skipped << { "publisher_run_id" => run.fetch("id"), "source_sha" => sha, "reason" => reason }
            next
          end
          RspecImpact.check(verification(sha) == manifest.fetch("verified_runs"), "verification_changed")
          paths = SHARDS.times.map do |index|
            destination = File.join(directory, "map-#{index}.json")
            extract(matching.first, "map-#{index}.json", destination, directory)
            destination
          end
          RspecImpact.check(paths.map { |path| Digest::SHA256.file(path).hexdigest } == manifest.fetch("map_sha256"), "artifact_digest_mismatch")
          validate_maps(manifest, paths)
          manifest["publisher_run_id"] = run.fetch("id")
          manifest["baseline_artifact_id"] = matching.first.fetch("id")
          manifest["baseline_download_seconds"] = @download_seconds
          manifest["baseline_download_bytes"] = @download_bytes
          manifest["skipped_baselines"] = skipped
          job = @client.jobs(run).find { |item| item["name"] == "publish" && item["conclusion"] == "success" }
          manifest["publisher_job_seconds"] = job ? Time.parse(job.fetch("completed_at")) - Time.parse(job.fetch("started_at")) : nil
          return [ manifest, paths ]
        rescue Unavailable, Crystalball::CI::InvalidEvidence => error
          raise Unavailable, "baseline_search_budget_exceeded" if error.message == "artifact_too_large"
          raise if %w[baseline_search_budget_exceeded github_unavailable].include?(error.message)

          skipped << { "publisher_run_id" => run.fetch("id"), "source_sha" => sha, "reason" => error.message }
        rescue JSON::ParserError, KeyError, TypeError, ArgumentError
          skipped << { "publisher_run_id" => run.fetch("id"), "source_sha" => sha, "reason" => "invalid_baseline" }
        end
        raise Unavailable, skipped.first&.fetch("reason") || "baseline_unavailable"
      end

      def ensure_commit(sha)
        RspecImpact.git(@root, "cat-file", "-e", "#{RspecImpact.revision(sha)}^{commit}")
      rescue Unavailable
        RspecImpact.git(@root, "fetch", "--no-tags", "origin", sha)
      end

      def validate_maps(manifest, paths)
        require "crystalball/ci"
        source = manifest.fetch("source_sha")
        evidence = { source_sha: source, recipe: manifest.fetch("recipe"), collection_id: manifest.fetch("collection_id"),
          shard_count: SHARDS, expected_spec_files: RspecImpact.inventory(@root, source) }
        records = Crystalball::CI::MapArtifact.read_all(paths: paths, collection: evidence, now: Time.now,
          max_age_seconds: @policy.age)
        RspecImpact.check(records.sum { |data, _| data.fetch("passed_example_counts").values.sum }.positive?, "empty_collection")
        evidence
      end

      private

      # @spec TEST-SUITE-055
      def validate_producer(sha)
        current = RspecImpact.revision(@client.head(@branch))
        [ sha, @policy_sha, current ].uniq.each { |revision| ensure_commit(revision) }
        RspecImpact.check(RspecImpact.ancestor?(@root, sha, @policy_sha) &&
          RspecImpact.ancestor?(@root, @policy_sha, current), "producer_not_on_main")
        RspecImpact.check(RspecImpact.recipe(@root, sha) == RspecImpact.recipe(@root, @policy_sha), "incompatible_recipe")
      end

      def verification(sha)
        Verification.new(client: @client, policy: @policy, repo: @repo, branch: @branch).call(sha)
      end

      def trusted_publisher?(run)
        run.is_a?(Hash) && run["path"] == PUBLISHER && run["event"] == "workflow_run" && run["head_branch"] == @branch &&
          run["status"] == "completed" && run["conclusion"] == "success" &&
          run.dig("repository", "full_name").to_s.casecmp?(@repo)
      end
    end
  end
end
