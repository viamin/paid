# frozen_string_literal: true

module ModelEvidence
  # Records versioned price observations from the OpenRouter models payload
  # that FreeModels::Sync already fetches, for models that already exist in
  # the catalog. Never creates catalog rows: pricing an OpenRouter model
  # Paid has not catalogued would change live routing, which this evidence
  # path must not do.
  #
  # @spec MODEL-EVIDENCE-002
  class OpenRouterPriceSync
    SOURCE = "openrouter_sync"
    ROUTE = "openrouter"
    TOKENS_PER_UNIT = BigDecimal("1000000")
    REQUIRED_FREE_PRICE_COMPONENTS = %w[prompt completion].freeze
    PRICE_COMPONENTS = {
      input_price: "prompt",
      cached_input_price: "cache_read",
      output_price: "completion"
    }.freeze
    UPSERT_CLAUSE = <<~SQL.squish
      billing_kind = EXCLUDED.billing_kind,
      currency = EXCLUDED.currency,
      units = EXCLUDED.units,
      input_price = EXCLUDED.input_price,
      cached_input_price = EXCLUDED.cached_input_price,
      output_price = EXCLUDED.output_price,
      pricing_conditions = EXCLUDED.pricing_conditions,
      expires_at = EXCLUDED.expires_at,
      retention_restriction = COALESCE(EXCLUDED.retention_restriction, llm_model_prices.retention_restriction),
      updated_at = EXCLUDED.updated_at
      WHERE llm_model_prices.operator_override = FALSE
    SQL

    Result = Data.define(:prices_recorded)

    def self.call(payloads:, observed_at: Time.current)
      new(payloads:, observed_at:).call
    end

    def initialize(payloads:, observed_at:)
      @payloads = Array(payloads)
      @observed_at = observed_at
    end

    def call
      rows = price_rows
      return Result.new(prices_recorded: 0) if rows.empty?

      LlmModelPrice.upsert_all(rows, unique_by: %i[llm_model_id route source observed_at], on_duplicate: Arel.sql(UPSERT_CLAUSE))
      Result.new(prices_recorded: rows.size)
    end

    private

    attr_reader :payloads, :observed_at

    def price_rows
      catalog_models = LlmModel.where(model_id: payloads.filter_map { |payload| payload["id"] }).index_by(&:model_id)
      payloads.filter_map do |payload|
        model = catalog_models[payload["id"]]
        next unless model

        price_attributes(payload).merge(llm_model_id: model.id, route: ROUTE, source: SOURCE,
          observed_at: observed_at, created_at: Time.current, updated_at: Time.current)
      end
    end

    def price_attributes(payload)
      pricing = payload["pricing"].to_h
      {
        billing_kind: free_route?(pricing) ? "free" : "api",
        currency: LlmModelPrice::DEFAULT_CURRENCY,
        units: LlmModelPrice::DEFAULT_UNITS,
        input_price: per_million(pricing["prompt"]),
        cached_input_price: per_million(pricing["cache_read"]),
        output_price: per_million(pricing["completion"]),
        pricing_conditions: { "upstream_pricing" => pricing },
        expires_at: parsed_expiration(payload["expiration_date"])
      }
    end

    def free_route?(pricing)
      return false unless REQUIRED_FREE_PRICE_COMPONENTS.all? { |component| per_million(pricing[component]) == 0 }

      PRICE_COMPONENTS.values.all? do |component|
        price = per_million(pricing[component])
        price.nil? || price.zero?
      end
    end

    # OpenRouter publishes per-token USD prices. "-1" and absent keys mean
    # the component price is unknown; "0" is an observed zero.
    def per_million(value)
      parsed = BigDecimal(value.to_s, exception: false)
      return nil if parsed.nil? || parsed.negative?

      (parsed * TOKENS_PER_UNIT).round(6)
    end

    def parsed_expiration(value)
      return nil if value.blank?

      Time.zone.parse(value.to_s)
    end
  end
end
