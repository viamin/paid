# frozen_string_literal: true

module ModelEvidence
  # Bounded, database-only evidence lookup for selection and display: one
  # requested model id (resolved through dated aliases when one matches),
  # the applicable price evidence per route, and the comparable
  # coding-benchmark evidence at the requested effort.
  #
  # The lookup makes no external calls — no OpenRouter client, no harness —
  # so admission and selection paths can call it without network I/O.
  # Provider-specific effort verification stays with callers using the
  # agent-harness contract: pass the runner-verified efforts in
  # `supported_efforts`; when supplied, that list takes precedence over the
  # catalog's declared reasoning effort values (the harness-derived contract
  # is the authority, and a disagreement with the catalog declaration is
  # not flagged).
  #
  # @spec MODEL-EVIDENCE-005
  # @spec MODEL-EVIDENCE-006
  # @spec MODEL-EVIDENCE-007
  # @spec MODEL-EVIDENCE-008
  class Lookup
    Result = Data.define(:requested_model_id, :resolved_model, :alias_row, :alias_redirect, :alias_changed,
      :prices, :benchmark, :fingerprint, :flags) do
      def route_price(route)
        prices[route]
      end

      def model_unknown?
        resolved_model.nil?
      end
    end

    def self.call(model_id:, as_of: nil, effort: nil, route: nil, supported_efforts: nil)
      new(model_id:, as_of:, effort:, route:, supported_efforts:).resolve
    end

    def initialize(model_id:, as_of:, effort:, route:, supported_efforts:)
      @model_id = model_id
      @as_of = as_of || Time.current
      @effort = effort
      @route = route
      @supported_efforts = supported_efforts
    end

    def resolve
      alias_row = ModelEvidence::ResolveAlias.call(alias_name: model_id, as_of: as_of)
      model = alias_row&.llm_model || LlmModel.find_by(model_id: model_id)
      alias_changed = alias_row.present? && newer_alias_row?(alias_row)

      prices = price_evidence(model)
      benchmark = ModelEvidence::BenchmarkEvidence.for(model: model, effort: effort, as_of: as_of,
        supported_efforts: supported_efforts)
      fingerprint = ModelEvidence::Fingerprint.for(model_id: model&.model_id, route: route, effort: effort,
        price_rows: price_rows(prices), benchmark_rows: benchmark.rows)

      Result.new(
        requested_model_id: model_id,
        resolved_model: model,
        alias_row: alias_row,
        alias_redirect: alias_redirect?(alias_row),
        alias_changed: alias_changed,
        prices: prices,
        benchmark: benchmark,
        fingerprint: fingerprint,
        flags: flags(model, alias_row, prices, benchmark, alias_changed)
      )
    end

    private

    attr_reader :model_id, :as_of, :effort, :route, :supported_efforts

    def price_evidence(model)
      routes = route ? [ route ] : LlmModelPrice::ROUTES
      routes.index_with do |each|
        ModelEvidence::PriceEvidence.for(model: model, route: each, as_of: as_of)
      end
    end

    def price_rows(prices)
      prices.values.filter_map(&:row) + prices.values.filter_map(&:potential_overage_row)
    end

    def alias_redirect?(alias_row)
      alias_row.present? && alias_row.llm_model.model_id != model_id
    end

    # Only a later row that redirects the alias to a different target makes
    # a saved estimate stale; a later row that keeps the same target leaves
    # the resolved evidence — and the fingerprint — unchanged.
    def newer_alias_row?(alias_row)
      LlmModelAlias.by_name(alias_row.alias_name)
        .where("effective_from > ?", as_of)
        .where.not(llm_model_id: alias_row.llm_model_id)
        .exists?
    end

    def flags(model, alias_row, prices, benchmark, alias_changed)
      flags = []
      flags << :model_unknown if model.blank?
      flags << :alias_redirect if alias_redirect?(alias_row)
      flags << :alias_changed if alias_changed
      prices.each_value { |evidence| flags.concat(evidence.flags) }
      flags.concat(benchmark.flags)
      flags.uniq
    end
  end
end
