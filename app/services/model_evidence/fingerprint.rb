# frozen_string_literal: true

module ModelEvidence
  # Fingerprints the exact evidence behind a lookup result: resolved
  # target, route, effort, and the identity (source, observation time,
  # rates, scores) of every price and benchmark row used. When the alias
  # target, an observed rate, or the effort changes, the fingerprint
  # changes, so any estimate recorded against the old fingerprint is
  # stale. Row ids are deliberately excluded so a re-imported fixture
  # reproduces the same fingerprint, and so is the lookup's wall-clock
  # as-of time: observation times already live inside each row identity,
  # so the fingerprint tracks the evidence, not the clock, and unchanged
  # evidence keeps a stable fingerprint across lookups at different times.
  #
  # @spec MODEL-EVIDENCE-006
  class Fingerprint
    def self.for(model_id:, route:, effort:, price_rows:, benchmark_rows:)
      payload = {
        model_id: model_id,
        route: route,
        effort: effort,
        prices: Array(price_rows).map { |row| price_identity(row) },
        benchmarks: Array(benchmark_rows).map { |row| benchmark_identity(row) }
      }
      Digest::SHA256.hexdigest(JSON.generate(payload))
    end

    def self.price_identity(row)
      {
        source: row.source,
        route: row.route,
        billing_kind: row.billing_kind,
        observed_at: row.observed_at&.utc&.iso8601,
        input_price: row.input_price&.to_s("F"),
        cached_input_price: row.cached_input_price&.to_s("F"),
        output_price: row.output_price&.to_s("F")
      }
    end

    def self.benchmark_identity(row)
      {
        benchmark_name: row.benchmark_name,
        benchmark_version: row.benchmark_version,
        source: row.source,
        effort: row.effort,
        score: row.score&.to_s("F"),
        evaluated_at: row.evaluated_at&.utc&.iso8601
      }
    end
  end
end
