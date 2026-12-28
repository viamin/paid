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
    PRICE_KEYS = %w[input_price cached_input_price output_price billing_kind].freeze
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
      price_rows = 0
      benchmark_rows = 0
      alias_rows = 0

      LlmModel.transaction do
        models_created = upsert_models(payload.fetch("models"))
        catalog = catalog_models(payload)
        price_rows = upsert_prices(payload, catalog)
        benchmark_rows = upsert_benchmarks(payload, catalog)
        alias_rows = upsert_aliases(payload)
      end

      result = Result.new(digest: digest, path: @path.to_s, models_created:, prices_upserted: price_rows,
        benchmarks_upserted: benchmark_rows, aliases_upserted: alias_rows)
      log_summary(result)
      result
    end

    private

    attr_reader :path, :reviewed_by, :source

    def raw_fixture
      File.read(path)
    end

    def digest
      Digest::SHA256.hexdigest(raw_fixture)
    end

    def catalog_models(payload)
      LlmModel.where(model_id: payload.fetch("models").map { |entry| entry.fetch("model_id") }).index_by(&:model_id)
    end

    def validate_structure!(payload)
      %w[observed_at models benchmark route].each do |key|
        raise ArgumentError, "model evidence fixture is missing #{key}" if payload[key].blank?
      end
      validate_price_shape!(payload.fetch("models"))
    end

    # The fixture file is a trust boundary: price entries may carry only the
    # known keys, and a violation must fail here, naming the fixture, rather
    # than surface later as an opaque bulk-insert error.
    def validate_price_shape!(models)
      models.each do |entry|
        Array(entry["prices"]).each do |price|
          raise ArgumentError, "model evidence fixture #{File.basename(path)} has a non-object price entry for #{entry['model_id']}" unless price.is_a?(Hash)

          unknown_keys = price.keys - PRICE_KEYS
          next if unknown_keys.empty?

          raise ArgumentError, "model evidence fixture #{File.basename(path)} has unknown price keys #{unknown_keys.join(', ')} for #{entry['model_id']}"
        end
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

    def upsert_prices(payload, catalog)
      observed_at = Time.zone.parse(payload.fetch("observed_at"))
      route = payload.fetch("route")
      conditions = { "basis" => payload["price_conditions"] }.compact
      rows = payload.fetch("models").flat_map do |entry|
        model = catalog.fetch(entry.fetch("model_id"))
        Array(entry["prices"]).map { |price| price_row(model, price, route, conditions, observed_at) }
      end
      return 0 if rows.empty?

      # Same evidence identity and same conflict rules as the scheduled
      # sync: a re-import updates the row it already wrote, keeps an
      # established retention restriction, and never overwrites an
      # operator-pinned row.
      LlmModelPrice.upsert_all(rows, unique_by: %i[llm_model_id route source observed_at],
        on_duplicate: Arel.sql(LlmModelPrice::UPSERT_CLAUSE))
      rows.size
    end

    # Builds the row from an explicit allowlist with every price component
    # key always present (nil when the fixture omits it), so all upserted
    # rows share one key set no matter how the fixture entries are shaped,
    # and the fixture cannot inject unexpected columns into the insert.
    def price_row(model, price, route, conditions, observed_at)
      row = {
        "llm_model_id" => model.id,
        "route" => route,
        "billing_kind" => price.fetch("billing_kind", "api"),
        "currency" => LlmModelPrice::DEFAULT_CURRENCY,
        "units" => LlmModelPrice::DEFAULT_UNITS,
        "input_price" => price["input_price"],
        "cached_input_price" => price["cached_input_price"],
        "output_price" => price["output_price"],
        "pricing_conditions" => conditions,
        "source" => source,
        "observed_at" => observed_at,
        "operator_override" => false,
        "created_at" => Time.current,
        "updated_at" => Time.current
      }
      validate_price_row!(model, row)
      row
    end

    # upsert_all bypasses validations, so the reviewed-import path checks
    # each row through the model first: an invalid fixture price (for
    # example a negative rate) fails here with the reason.
    def validate_price_row!(model, row)
      record = LlmModelPrice.new(row)
      record.llm_model = model
      return if record.valid?

      raise ArgumentError, "model evidence fixture #{File.basename(path)} has an invalid price row for #{model.model_id}: #{record.errors.full_messages.join(', ')}"
    end

    def upsert_benchmarks(payload, catalog)
      benchmark = payload.fetch("benchmark")
      evaluated_at = Time.zone.parse(payload.fetch("observed_at"))
      count = 0
      payload.fetch("models").each do |entry|
        model = catalog.fetch(entry.fetch("model_id"))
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
      row.score = benchmark_score(result, model)
      row.test_conditions = benchmark["test_conditions"]
      if reviewed_by
        row.reviewed_by = reviewed_by
        row.reviewed_at = Time.current
      end
      row.save!
    end

    # A score is a percentage on one benchmark: a fixture that carries no
    # numeric score fails here, naming the fixture and the model, instead of
    # surfacing an opaque numeric conversion error.
    def benchmark_score(result, model)
      score = BigDecimal(result["score"].to_s, exception: false)
      return score if score

      raise ArgumentError, "model evidence fixture #{File.basename(path)} has no numeric score for #{model.model_id}"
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

    def log_summary(result)
      Rails.logger.info(
        message: "model_evidence.import_completed",
        fixture: File.basename(path),
        digest: digest,
        models_created: result.models_created,
        prices_upserted: result.prices_upserted,
        benchmarks_upserted: result.benchmarks_upserted,
        aliases_upserted: result.aliases_upserted,
        reviewed: reviewed_by.present?
      )
    end
  end
end
