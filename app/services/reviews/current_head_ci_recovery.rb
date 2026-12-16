# frozen_string_literal: true

require "digest"
require "json"

module Reviews
  # @spec CONTAINER-RUNTIME-081
  class CurrentHeadCiRecovery
    METADATA_KEY = "ci_validation_recovery"
    VERSION = 1

    def self.context(checks:, head_sha:)
      new(checks:, head_sha:).context
    end

    def self.claimed?(project:, pr_number:, context:)
      project.agent_runs.where(goal: "review", trigger_type: "automatic", source_pull_request_number: pr_number)
        .where("external_metadata @> ?::jsonb", { METADATA_KEY => context.slice("fingerprint") }.to_json)
        .exists?
    end

    def initialize(checks:, head_sha:)
      @checks = Array(checks)
      @head_sha = head_sha
    end

    def context
      return unless head_sha.match?(/\A[0-9a-f]{40}\z/)

      attempts = checks.filter_map { |check| successful_attempt(check) }.uniq.sort_by { |attempt| [ attempt.fetch("kind"), attempt.fetch("id") ] }
      return if attempts.empty?

      payload = { "version" => VERSION, "head_sha" => head_sha, "attempts" => attempts }
      payload.merge("fingerprint" => Digest::SHA256.hexdigest(JSON.generate(payload)))
    end

    private

    attr_reader :checks, :head_sha

    def successful_attempt(check)
      return unless check.is_a?(Hash) && check[:head_sha] == head_sha
      return unless check[:status] == "completed" && check[:conclusion] == "success"

      if check[:workflow_run] == true
        id = check[:workflow_run_id]
        { "kind" => "workflow_run", "id" => id } if positive_integer?(id)
      elsif positive_integer?(check[:id])
        { "kind" => "check_run", "id" => check[:id] }
      end
    end

    def positive_integer?(value)
      value.is_a?(Integer) && value.positive?
    end
  end
end
