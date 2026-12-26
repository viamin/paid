# frozen_string_literal: true

require "set"

module Ci
  module CheckRuns
    # @spec STAGED-CI-010
    def self.current(checks:, workflow_runs:, head_sha:)
      return checks if workflow_runs.any? { |run| run[:name] == "truncated_results_sentinel" }

      superseded = workflow_runs.flat_map do |run|
        next [] unless run[:head_sha] == head_sha && run[:id].is_a?(Integer) && run[:id].positive? &&
          run[:workflow_id].is_a?(Integer) && run[:workflow_id].positive? && run[:superseded_run_ids].is_a?(Array)

        run[:superseded_run_ids].select { |id| id.is_a?(Integer) && id.positive? && id < run[:id] }
      end.to_set

      checks.reject do |check|
        check[:app_slug] == "github-actions" && check[:head_sha] == head_sha && superseded.include?(check[:workflow_run_id])
      end
    end
  end
end
