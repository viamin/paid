# frozen_string_literal: true

module Reviews
  # Historical environment stops are not executed automatic reviews.
  # @spec CONTAINER-RUNTIME-084
  class EnvironmentBlockedRuns
    KEY = "automatic_review_dependencies"
    RECEIPT = { "version" => 1, "status" => "unavailable", "reason" => "compatible_image_unavailable" }.freeze

    PRE_START_CATEGORY = "infrastructure_pre_start"

    # @spec REVIEW-RESULT-005
    def self.pre_start_failure?(run)
      run.status == "failed" && run.review_execution_diagnostics["agent_result_category"] == PRE_START_CATEGORY
    end

    def self.blocked?(run)
      return false unless run.goal == "review" && run.trigger_type == "automatic"

      return true if pre_start_failure?(run)

      state = run.external_metadata.to_h[KEY]
      state.is_a?(Hash) && RECEIPT.all? { |key, value| state[key] == value }
    end

    def self.exclude(scope)
      scope.where.not(<<~SQL.squish, { KEY => RECEIPT }.to_json, PRE_START_CATEGORY)
        goal = 'review' AND trigger_type = 'automatic' AND (
          COALESCE(external_metadata @> ?::jsonb, FALSE) OR
          (status = 'failed' AND COALESCE(review_execution_diagnostics->>'agent_result_category', '') = ?)
        )
      SQL
    end
  end
end
