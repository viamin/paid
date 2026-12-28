# frozen_string_literal: true

module ModelEvidence
  # Resolves the applicable price row for one route at an as-of time and
  # explains why no usable price exists when it does not. A missing price
  # component is reported as missing — it is never read as zero. Only an
  # observed zero or a free route yields zero cost.
  #
  # @spec MODEL-EVIDENCE-001
  # @spec MODEL-EVIDENCE-007
  class PriceEvidence
    COMPONENTS = %i[input_price cached_input_price output_price].freeze
    REQUIRED_COMPONENTS = %i[input_price output_price].freeze

    Evidence = Data.define(:route, :status, :row, :potential_overage_row, :missing_components) do
      def free?
        row&.billing_kind == "free"
      end

      # True only for an explicit zero: a free route, or observed zero rates
      # on required components with no charged cached-input component. Never
      # true because prices are missing.
      def zero_cost?
        return true if free?
        return false unless row

        row.input_price == 0 && row.output_price == 0 && [ nil, 0 ].include?(row.cached_input_price)
      end

      def flags
        flags = []
        flags << :"#{status}_price"
        flags << :free_route if free?
        flags << :potential_overage if potential_overage_row.present?
        missing_components.each { |component| flags << :"#{component}_missing" }
        flags
      end
    end

    def self.for(model:, route:, as_of:)
      new(model:, route:, as_of:).resolve
    end

    def initialize(model:, route:, as_of:)
      @model = model
      @route = route
      @as_of = as_of
    end

    def resolve
      return Evidence.new(route: route, status: "unavailable", row: nil, potential_overage_row: nil, missing_components: []) unless @model

      if route == "subscription"
        resolve_subscription
      else
        resolve_metered
      end
    end

    private

    attr_reader :model, :route, :as_of

    def resolve_metered
      newest = newest_row(model.llm_model_prices.by_route(route))
      return unavailable unless newest

      return expired(newest) if newest.expired?(as_of)

      missing = missing_components(newest)
      status = required_missing?(missing) ? "incomplete" : "available"
      Evidence.new(route: route, status: status, row: newest, potential_overage_row: nil, missing_components: missing)
    end

    def resolve_subscription
      quota = newest_row(model.llm_model_prices.by_route(route).where(billing_kind: "subscription_quota"))
      overage = newest_row(model.llm_model_prices.by_route(route).where(billing_kind: "overage"))
      overage = nil if overage&.expired?(as_of)
      return Evidence.new(route: route, status: "unavailable", row: nil, potential_overage_row: overage, missing_components: []) if quota.nil?

      return expired(quota) if quota.expired?(as_of)

      Evidence.new(route: route, status: "available", row: quota, potential_overage_row: overage, missing_components: [])
    end

    # Operator-pinned rows outrank newer scheduled-sync observations: a
    # pinned price (and its retention restriction) stays selected even
    # after later syncs append newer rows for the route.
    def newest_row(scope)
      scope.where(observed_at: ..as_of).order(operator_override: :desc, observed_at: :desc, id: :desc).first
    end

    def unavailable
      Evidence.new(route: route, status: "unavailable", row: nil, potential_overage_row: nil, missing_components: [])
    end

    def expired(row)
      Evidence.new(route: route, status: "expired", row: row, potential_overage_row: nil, missing_components: [])
    end

    def missing_components(row)
      return [] unless row.cash?

      COMPONENTS.select { |component| row.public_send(component).nil? }
    end

    def required_missing?(missing)
      (REQUIRED_COMPONENTS & missing).present?
    end
  end
end
