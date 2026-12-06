# frozen_string_literal: true

module Reviews
  # Review runs that never reached an agent because the prepared dependency
  # environment was not available.
  #
  # A missing prepared environment is not a code-review finding and not an
  # executed agent failure: such a run consumes no completed review round, no
  # review-goal retry allowance and no agent-execution failure streak. The
  # run keeps its recorded receipt and stays visible in history, so the
  # consumed history is reconciled rather than reset.
  # @spec CONTAINER-RUNTIME-084
  class EnvironmentBlockedRuns
    KEY = "automatic_review_dependencies"
    REASONS = %w[compatible_image_unavailable].freeze

    def self.blocked?(run)
      state = run.external_metadata.to_h[KEY]
      state.is_a?(Hash) && state["version"] == 1 && state["status"] == "unavailable" &&
        REASONS.include?(state["reason"])
    end

    # Removes environment-blocked runs from a review-run scope.
    def self.exclude(scope)
      scope.where.not("COALESCE(external_metadata -> ? ->> 'reason', '') IN (?)", KEY, REASONS)
    end
  end
end
