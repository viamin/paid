# frozen_string_literal: true

require "digest"
require "json"
require "time"

module CloseoutVerifications
  # Projects a trusted collector snapshot. No provider or archive reads belong
  # here: callers include locked acceptance audits and interactive Inbox views.
  class HostedCiEvidence
    IMPLEMENTATION_SHA256 = Digest::SHA256.file(__FILE__).hexdigest.freeze
    MAX_BYTES = 16_384
    PAYLOAD_KEYS = %w[kind environment provider_outcome coverage_outcome workflow summary report_observations
      jobs artifacts collection_reason historical_summary].freeze
    Result = Data.define(:fields, :reasons)

    def self.call(...) = new(...).call

    def initialize(row:, mapping:, issue:, evidence:, observed_at:)
      @row, @mapping, @issue, @evidence, @observed_at = row, mapping, issue, evidence, observed_at
    end

    # @spec HOSTED-CI-EVIDENCE-007 HOSTED-CI-EVIDENCE-008 HOSTED-CI-EVIDENCE-011
    def call
      reasons = []
      raw = evidence["hosted_ci"]
      payload = raw.is_a?(Hash) ? raw.slice(*PAYLOAD_KEYS) : {}
      truncated = JSON.generate(raw).bytesize > MAX_BYTES
      payload = {} if truncated
      reasons << "hosted_evidence_truncated" if truncated
      reasons << "hosted_identity_mismatch" unless identity_matches?(payload)
      reasons << "hosted_proof_changed" unless local_contract_current?
      provider_time = parse_time(evidence["hosted_observed_at"])
      expires_at = provider_time + mapping.freshness_seconds if provider_time && mapping
      if provider_time.nil?
        reasons << "hosted_observation_time_unavailable"
      elsif provider_time > observed_at || row.completed_at.nil? || provider_time > row.completed_at
        reasons << "hosted_observation_time_invalid"
      elsif expires_at && expires_at <= observed_at
        reasons << "hosted_observation_expired"
      end
      if %w[waiting stale wrong_identity].include?(evidence["outcome"])
        reasons << "hosted_observation_not_current"
      end
      if evidence["outcome"] == "passed" && !complete_execution?(payload)
        reasons << "hosted_coverage_incomplete"
      end
      Result.new({ "kind" => "hosted_ci", "hosted_ci" => projected_payload(payload),
        "hosted_observed_at" => provider_time&.utc&.iso8601(6), "expires_at" => expires_at&.utc&.iso8601(6),
        "environment" => { "mapping_environment_class" => "github_actions", "provider" => "github_actions" },
        "evidence_truncated" => truncated }, reasons)
    rescue JSON::GeneratorError, JSON::NestingError
      Result.new({ "kind" => "hosted_ci", "hosted_ci" => {}, "evidence_truncated" => true },
        [ "hosted_evidence_malformed" ])
    end

    private

    attr_reader :row, :mapping, :issue, :evidence, :observed_at

    def parse_time(value)
      Time.iso8601(value) if value.is_a?(String)
    rescue ArgumentError
      nil
    end

    def local_contract_current?
      return false unless mapping&.execution_path == "hosted_ci"

      match = /\A#{Regexp.escape(HostedCiContract::PROFILE)}:([1-9]\d{0,18}):([0-9a-f]{40})\z/.match(mapping.target_version)
      return false unless match

      expected = HostedCiContract.build(repository: issue.project.full_name, workflow_path: mapping.target_key,
        workflow_id: match[1].to_i, definition_sha: match[2], implementation_digest: HostedCiContract.implementation_digest)
      expected == { key: mapping.target_key, version: mapping.target_version, digest: mapping.target_digest }
    rescue HostedCiContract::Error
      false
    end

    def identity_matches?(payload)
      request = row.provider_request
      return false unless mapping && request.is_a?(Hash) && payload["kind"] == "hosted_ci" &&
        payload["environment"] == "github_actions" && row.environment_class == "github_actions" &&
        request["expected_head_sha"] == row.expected_head_sha && row.expected_head_sha.is_a?(String) &&
        row.expected_head_sha.match?(/\A[0-9a-f]{40}\z/) &&
        %w[run_id attempt].all? { |key| request[key].is_a?(Integer) && request[key].positive? }

      match = /\A#{Regexp.escape(HostedCiContract::PROFILE)}:([1-9]\d{0,18}):[0-9a-f]{40}\z/.match(mapping.target_version)
      return false unless match

      expected = { "repository" => issue.project.full_name, "path" => mapping.target_key,
        "workflow_id" => match[1].to_i, "run_id" => request["run_id"], "attempt" => request["attempt"],
        "expected_head_sha" => row.expected_head_sha, "profile" => HostedCiContract::PROFILE }
      return false unless payload["workflow"] == expected

      summary = payload["summary"].presence || payload["report_observations"]
      return true unless summary.is_a?(Hash) && summary["context"].is_a?(Hash)

      context = summary.fetch("context")
      return false unless context["run_id"] == request["run_id"].to_s && context["attempt"] == request["attempt"].to_s
      if context["event_name"] == "pull_request"
        context["pr_head_sha"] == row.expected_head_sha && context["pr_number"] == row.pr_number.to_s &&
          context["base_ref"] == request["base_ref"]
      else
        context["event_name"] == "push" && context["candidate_sha"] == row.expected_head_sha
      end
    end

    # The shared verifier established coverage. These guards require its typed
    # successful-execution summary rather than reinterpreting report counts.
    def complete_execution?(payload)
      summary = payload["summary"]
      return false unless payload["provider_outcome"] == "success" && payload["coverage_outcome"] == "complete" && summary.is_a?(Hash)

      summary["context"].is_a?(Hash) && complete_provider_rows?(payload) &&
        summary["scope"] == "full" && summary["shard_count"] == 5 && summary["coverage_indices"] == [ 0, 1, 2, 3, 4 ] &&
        summary["full_rspec_execution_complete"] == true && summary["execution_authority_verified"] == true &&
        summary["report_coverage_complete"] == true && summary["failed_example_count"] == 0 &&
        summary["errors_outside_of_examples_count"] == 0
    end

    def complete_provider_rows?(payload)
      jobs, artifacts = payload.values_at("jobs", "artifacts")
      return false unless jobs.is_a?(Array) && jobs.size <= 100 && jobs.all? { |job| job.is_a?(Hash) } &&
        artifacts.is_a?(Array) && artifacts.all? { |artifact| artifact.is_a?(Hash) }
      return false unless artifacts.size == CollectHostedCi::ARTIFACT_NAMES.size && artifacts.all? { |artifact| artifact["name"].is_a?(String) }
      return false unless artifacts.map { |artifact| artifact["name"] }.sort == CollectHostedCi::ARTIFACT_NAMES.sort
      return false unless artifacts.all? do |artifact|
        artifact["id"].is_a?(Integer) && artifact["id"].positive? && artifact["digest"].is_a?(String) &&
          artifact["digest"].match?(/\Asha256:[0-9a-f]{64}\z/)
      end

      CollectHostedCi::JOB_STEPS.keys.all? do |name|
        selected = jobs.select { |job| job["name"] == name }
        selected.one? && selected.first["id"].is_a?(Integer) && selected.first["id"].positive? &&
          selected.first["status"] == "completed" && selected.first["conclusion"] == "success"
      end
    end

    def projected_payload(payload)
      projected = payload.dup
      if projected["workflow"].is_a?(Hash)
        projected["workflow"] = projected["workflow"].slice("repository", "path", "workflow_id", "run_id", "attempt", "expected_head_sha", "profile")
      end
      %w[jobs artifacts].each do |key|
        next unless projected[key].is_a?(Array)

        keys = key == "jobs" ? %w[id name status conclusion] : %w[id name digest size_in_bytes]
        projected[key] = projected[key].filter_map { |row| row.slice(*keys) if row.is_a?(Hash) }
          .sort_by { |row| [ row["id"].to_s, row["name"].to_s ] }
      end
      projected
    end
  end
end
