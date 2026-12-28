# frozen_string_literal: true

module ModelEvidence
  # Records versioned price observations from the OpenRouter models payload
  # that FreeModels::Sync already fetches, for models that already exist in
  # the catalog. Never creates catalog rows: pricing an OpenRouter model
  # Paid has not catalogued would change live routing, which this evidence
  # path must not do. Bounds its own observation history: rows older than
  # RETENTION_WINDOW are pruned down to the newest observation per evidence
  # identity, so a scheduled daily run cannot grow the table without limit.
  #
  # @spec MODEL-EVIDENCE-002
  class OpenRouterPriceSync
    SOURCE = "openrouter_sync"
    ROUTE = "openrouter"
    TOKENS_PER_UNIT = BigDecimal("1000000")
    RETENTION_WINDOW = 365.days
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

    Result = Data.define(:prices_recorded, :observations_pruned)

    def self.call(payloads:, observed_at: Time.current)
      new(payloads:, observed_at:).call
    end

    def initialize(payloads:, observed_at:)
      @payloads = Array(payloads)
      @observed_at = observed_at
    end

    def call
      rows = price_rows
      if rows.any?
        LlmModelPrice.upsert_all(rows, unique_by: %i[llm_model_id route source observed_at], on_duplicate: Arel.sql(UPSERT_CLAUSE))
      end
      Result.new(prices_recorded: rows.size, observations_pruned: prune_stale_observations)
    end

    private

    attr_reader :payloads, :observed_at

    def price_rows
      catalog_models = LlmModel.where(model_id: catalog_model_ids).index_by(&:model_id)
      restrictions = prior_retention_restrictions(catalog_models.values)
      recorded_model_ids = {}
      payloads.filter_map do |payload|
        model = resolve_catalog_model(payload, catalog_models)
        next if model.nil? || recorded_model_ids.key?(model.id)

        recorded_model_ids[model.id] = true
        price_attributes(payload).merge(llm_model_id: model.id, route: ROUTE, source: SOURCE,
          retention_restriction: restrictions[model.id], observed_at: observed_at,
          created_at: Time.current, updated_at: Time.current)
      end
    end

    # OpenRouter publishes provider-qualified ids ("openai/gpt-5.6-terra")
    # while the catalog keys seeded rows by the bare model id, so a payload
    # matches the catalog row stored under either form (the same convention
    # as Runner#direct_outbound_catalog_model_id_candidates). Two payloads
    # that resolve to the same catalog row collapse onto the first, since
    # one run observes one price per model at one observation time.
    def resolve_catalog_model(payload, catalog_models)
      catalog_model_candidates(payload["id"]).filter_map { |candidate| catalog_models[candidate] }.first
    end

    def catalog_model_candidates(model_id)
      [ model_id.to_s, model_id.to_s.split("/", 2).last ].uniq
    end

    def catalog_model_ids
      payloads.flat_map { |payload| catalog_model_candidates(payload["id"]) }.uniq
    end

    # Carries the newest observed retention restriction for the model and
    # route forward onto appended rows, matching the COALESCE in
    # UPSERT_CLAUSE: a restriction set on an earlier observation (for
    # example an operator-pinned zero-data-retention row) survives later
    # syncs even though each run appends a fresh row.
    def prior_retention_restrictions(models)
      LlmModelPrice.where(llm_model_id: models.map(&:id), route: ROUTE)
        .where.not(retention_restriction: nil)
        .select(:llm_model_id, :retention_restriction)
        .order(observed_at: :desc, id: :desc)
        .each_with_object({}) { |row, index| index[row.llm_model_id] ||= row.retention_restriction }
    end

    # Deletes this source's observations older than the retention window,
    # keeping the newest row per (model, route, source) so a model's last
    # price evidence never disappears. Rows from other sources (operator,
    # imports) are never pruned here.
    def prune_stale_observations
      stale = LlmModelPrice.where(source: SOURCE).where(observed_at: ...RETENTION_WINDOW.ago)
      newest_stale_ids = stale.select("DISTINCT ON (llm_model_id, route, source) id")
        .order(:llm_model_id, :route, :source, observed_at: :desc, id: :desc)
      stale.where.not(id: newest_stale_ids).delete_all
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
