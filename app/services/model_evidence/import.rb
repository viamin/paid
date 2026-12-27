# frozen_string_literal: true

module ModelEvidence
  # Imports a model-evidence fixture (prices, coding benchmarks, aliases)
  # through the reviewed-import path. Re-importing the same fixture is
  # idempotent, so a fixture is reproducible: same file, same rows, same
  # lookup fingerprints.
  #
  # Catalog safety: a model id missing from the catalog gets an inert sample
  # row (catalog_source "sample", inactive). A model id that already exists
  # is left untouched — importing evidence must never change live routing
  # fields on real catalog rows.
  #
  # @spec MODEL-EVIDENCE-004
  # @spec MODEL-EVIDENCE-009
  class Import
    SAMPLE_CATALOG_SOURCE = "sample"
    Result = Data.define(:digest, :path, :models_created, :prices_upserted, :benchmarks_upserted, :aliases_upserted)

    def self.call(path:, reviewed_by: nil, source: "sample_import")
      new(path:, reviewed_by:, source:).call
    end

    def initialize(path:, reviewed_by:, source:)
      @path = Pathname.new(path)
      @reviewed_by = reviewed_by
      @source = source
    end

    def call
      payload = JSON.parse(raw_fixture)
      validate_structure!(payload)

      models_created = 0
      price_rows = []
      benchmark_rows = []
      alias_rows = []

      LlmModel.transaction do
        models_created = upsert_models(payload.fetch("models"))
        price_rows = upsert_prices(payload)
        benchmark_rows = upsert_benchmarks(payload)
        alias_rows = upsert_aliases(payload)
      end

      log_summary(payload)
      Result.new(digest: digest, path: @path.to_s, models_created:, prices_upserted: price_rows,
        benchmarks_upserted: benchmark_rows, aliases_upserted: alias_rows)
    end

    private

    attr_reader :path, :reviewed_by, :source

    def raw_fixture
      File.read(path)
    end

    def digest
      Digest::SHA256.hexdigest(raw_fixture)
    end

    def validate_structure!(payload)
      %w[observed_at models benchmark route].each do |key|
        raise ArgumentError, "model evidence fixture is missing #{key}" if payload[key].blank?
      end
    end

    def upsert_models(models)
      created = 0
      models.each do |entry|
        next if LlmModel.exists?(model_id: entry.fetch("model_id"))

        LlmModel.create!(model_id: entry.fetch("model_id"), display_name: entry.fetch("display_name"),
          provider: entry.fetch("provider"), category: "coding", pricing_tier: "paid",
          catalog_source: SAMPLE_CATALOG_SOURCE, active: false)
        created += 1
      end
      created
    end

    def upsert_prices(payload)
      observed_at = Time.zone.parse(payload.fetch("observed_at"))
      route = payload.fetch("route")
      conditions = { "basis" => payload["price_conditions"] }.compact
      rows = payload.fetch("models").flat_map do |entry|
        model = LlmModel.find_by!(model_id: entry.fetch("model_id"))
        Array(entry["prices"]).map do |price|
          price.merge("llm_model_id" => model.id, "route" => route, "billing_kind" => price.fetch("billing_kind", "api"),
            "currency" => LlmModelPrice::DEFAULT_CURRENCY, "units" => LlmModelPrice::DEFAULT_UNITS,
            "pricing_conditions" => conditions, "source" => source, "observed_at" => observed_at,
            "operator_override" => false, "created_at" => Time.current, "updated_at" => Time.current)
        end
      end
      LlmModelPrice.upsert_all(rows, unique_by: %i[llm_model_id route source observed_at],
        on_duplicate: Arel.sql(ModelEvidence::OpenRouterPriceSync::UPSERT_CLAUSE))
      rows.size
    end

    def upsert_benchmarks(payload)
      benchmark = payload.fetch("benchmark")
      evaluated_at = Time.zone.parse(payload.fetch("observed_at"))
      count = 0
      payload.fetch("models").each do |entry|
        model = LlmModel.find_by!(model_id: entry.fetch("model_id"))
        Array(entry["benchmarks"]).each do |result|
          upsert_benchmark_row(model, benchmark, result, evaluated_at)
          count += 1
        end
      end
      count
    end

    def upsert_benchmark_row(model, benchmark, result, evaluated_at)
      identity = {
        llm_model: model, benchmark_name: benchmark.fetch("name"), benchmark_version: benchmark.fetch("version"),
        source: benchmark.fetch("source"), evaluated_model: result.fetch("evaluated_model"),
        effort: result["effort"], evaluated_at: evaluated_at
      }
      row = ModelBenchmarkResult.find_by(identity) || ModelBenchmarkResult.new(identity)
      row.score = BigDecimal(result.fetch("score").to_s)
      row.test_conditions = benchmark["test_conditions"]
      if reviewed_by
        row.reviewed_by = reviewed_by
        row.reviewed_at = Time.current
      end
      row.save!
    end

    def upsert_aliases(payload)
      observed_at = Time.zone.parse(payload.fetch("observed_at"))
      count = 0
      Array(payload["aliases"]).each do |entry|
        target = LlmModel.find_by!(model_id: entry.fetch("target_model_id"))
        LlmModelAlias.find_or_create_by!(alias_name: entry.fetch("alias_name"), effective_from: observed_at) do |row|
          row.llm_model = target
          row.source = source
        end
        count += 1
      end
      count
    end

    def log_summary(payload)
      Rails.logger.info(
        message: "model_evidence.import_completed",
        fixture: File.basename(path),
        digest: digest,
        models_created: payload.fetch("models").size,
        reviewed: reviewed_by.present?
      )
    end
  end
end
