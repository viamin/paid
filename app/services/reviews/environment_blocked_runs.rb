# frozen_string_literal: true

module Reviews
  # Historical environment stops are not executed automatic reviews.
  # @spec CONTAINER-RUNTIME-084
  class EnvironmentBlockedRuns
    KEY = "automatic_review_dependencies"
    RECEIPT = { "version" => 1, "status" => "unavailable", "reason" => "compatible_image_unavailable" }.freeze

    def self.blocked?(run)
      return false unless run.goal == "review" && run.trigger_type == "automatic"

      state = run.external_metadata.to_h[KEY]
      state.is_a?(Hash) && RECEIPT.all? { |key, value| state[key] == value }
    end

    def self.exclude(scope)
      scope.where.not("goal = ? AND trigger_type = ? AND COALESCE(external_metadata @> ?::jsonb, FALSE)",
        "review", "automatic", { KEY => RECEIPT }.to_json)
    end
  end
end
