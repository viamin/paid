# frozen_string_literal: true

require "rails_helper"

# @spec MODEL-EVIDENCE-004
# @spec MODEL-EVIDENCE-009
RSpec.describe ModelEvidence::Import do
  let(:fixture_path) { Rails.root.join("db/fixtures/model_evidence/worked-example-2026-12-27.json") }
  let(:reviewer) { create(:user) }

  describe ".call with the #6559 worked example fixture" do
    it "imports the dated sample data with the documented counts" do
      result = described_class.call(path: fixture_path, reviewed_by: reviewer)

      aggregate_failures do
        expect(result.models_created).to eq(5)
        expect(result.prices_upserted).to eq(5)
        expect(result.benchmarks_upserted).to eq(6)
        expect(result.aliases_upserted).to eq(1)
        expect(result.digest).to match(/\A[0-9a-f]{64}\z/)
      end
    end

    it "creates inert sample catalog rows for missing model ids" do
      described_class.call(path: fixture_path, reviewed_by: reviewer)

      helium = LlmModel.find_by!(model_id: "google/gemini-helium")

      expect(helium).to have_attributes(catalog_source: "sample", active: false, provider: "google")
      expect(LlmModel.where(catalog_source: "sample").count).to eq(5)
      expect(LlmModel.dropdown_options_for("google")).not_to include(helium)
    end

    it "attaches versioned price rows with source, observation time, currency, units, and conditions" do
      described_class.call(path: fixture_path, reviewed_by: reviewer)

      helium = LlmModel.find_by!(model_id: "google/gemini-helium")

      expect(helium.llm_model_prices.sole).to have_attributes(
        route: "openrouter",
        billing_kind: "api",
        source: "sample_import",
        currency: "USD",
        units: "per_million_tokens",
        input_price: 1.5,
        output_price: 7.5,
        cached_input_price: nil,
        observed_at: Time.utc(2026, 12, 27),
        expires_at: nil
      )
      expect(helium.llm_model_prices.sole.pricing_conditions)
        .to include("basis" => "Standard OpenRouter prices in USD per million input / output tokens")
    end

    it "records benchmark name, version, source, evaluated model, effort, conditions, score, and date" do
      described_class.call(path: fixture_path, reviewed_by: reviewer)

      carbon = LlmModel.find_by!(model_id: "google/gemini-4-carbon")

      expect(carbon.model_benchmark_results.sole).to have_attributes(
        benchmark_name: "Terminal-Bench",
        benchmark_version: "4.1",
        source: "artificial_analysis",
        effort: "high",
        score: 66.7,
        evaluated_model: "google/gemini-4-carbon",
        evaluated_at: Time.utc(2026, 12, 27)
      )
    end

    it "keeps the medium-effort score distinct from the high-effort score" do
      described_class.call(path: fixture_path, reviewed_by: reviewer)

      helium = LlmModel.find_by!(model_id: "google/gemini-helium")

      expect(helium.model_benchmark_results.for_effort("high").map(&:score)).to contain_exactly(58.6)
      expect(helium.model_benchmark_results.for_effort("medium").map(&:score)).to contain_exactly(39.4)
    end

    it "resolves the imported alias to its dated target" do
      described_class.call(path: fixture_path, reviewed_by: reviewer)

      alias_row = LlmModelAlias.find_by!(alias_name: "gemini-helium")

      expect(alias_row.llm_model).to eq(LlmModel.find_by!(model_id: "google/gemini-helium"))
      expect(alias_row.effective_from).to eq(Time.utc(2026, 12, 27))
    end

    it "stamps the reviewed import on the benchmark rows" do
      described_class.call(path: fixture_path, reviewed_by: reviewer)

      expect(ModelBenchmarkResult.count).to eq(6)
      expect(ModelBenchmarkResult.all).to all(have_attributes(reviewed_by: reviewer))
      expect(ModelBenchmarkResult.all).to all(be_reviewed)
    end

    it "records every benchmark row with a review attribution and a non-reviewed import leaves review state untouched" do
      described_class.call(path: fixture_path, reviewed_by: reviewer)
      described_class.call(path: fixture_path)

      expect(ModelBenchmarkResult.count).to eq(6)
      expect(ModelBenchmarkResult.all).to all(have_attributes(reviewed_by: reviewer))
    end

    it "never writes a benchmark score into a catalog capability score" do
      described_class.call(path: fixture_path, reviewed_by: reviewer)

      expect(LlmModel.where(catalog_source: "sample")).to all(have_attributes(capability_score: nil))
    end

    it "is idempotent: re-importing the same fixture adds no rows and keeps the digest" do
      first = described_class.call(path: fixture_path, reviewed_by: reviewer)

      expect {
        second = described_class.call(path: fixture_path, reviewed_by: reviewer)
        expect(second.digest).to eq(first.digest)
      }.not_to change { [ LlmModel.count, LlmModelPrice.count, ModelBenchmarkResult.count, LlmModelAlias.count ] }
    end

    it "logs the catalog rows it created, not the fixture's model count" do
      allow(Rails.logger).to receive(:info).and_call_original

      described_class.call(path: fixture_path, reviewed_by: reviewer)
      described_class.call(path: fixture_path, reviewed_by: reviewer)

      expect(Rails.logger).to have_received(:info).with(
        hash_including(message: "model_evidence.import_completed", models_created: 0)
      )
    end

    it "reproduces the same lookup fingerprint when re-imported after a full teardown" do
      described_class.call(path: fixture_path, reviewed_by: reviewer)
      first = ModelEvidence::Lookup.call(model_id: "google/gemini-helium", as_of: Time.utc(2026, 12, 28),
        effort: "high", route: "openrouter").fingerprint

      LlmModelPrice.delete_all
      ModelBenchmarkResult.delete_all
      LlmModelAlias.delete_all
      LlmModel.where(catalog_source: "sample").delete_all
      described_class.call(path: fixture_path, reviewed_by: reviewer)

      expect(ModelEvidence::Lookup.call(model_id: "google/gemini-helium", as_of: Time.utc(2026, 12, 28),
        effort: "high", route: "openrouter").fingerprint).to eq(first)
    end

    it "imports fixtures whose price entries carry different component key sets" do
      variant_path = Rails.root.join("tmp/mixed-component-fixture.json")
      File.write(variant_path, mixed_component_fixture)

      result = described_class.call(path: variant_path, reviewed_by: reviewer)

      aggregate_failures do
        expect(result.prices_upserted).to eq(2)
        expect(LlmModel.find_by!(model_id: "openai/first").llm_model_prices.sole).to have_attributes(
          input_price: 1.0, cached_input_price: nil, output_price: 5.0
        )
        expect(LlmModel.find_by!(model_id: "openai/second").llm_model_prices.sole).to have_attributes(
          input_price: 1.5, cached_input_price: 0.15, output_price: 7.5
        )
      end
    end

    it "rejects a fixture carrying unknown price keys" do
      bad_path = Rails.root.join("tmp/unknown-price-keys-fixture.json")
      File.write(bad_path, mixed_component_fixture do |payload|
        payload["models"].first["prices"].first["operator_override"] = true
      end)

      expect { described_class.call(path: bad_path, reviewed_by: reviewer) }
        .to raise_error(ArgumentError, /unknown price keys operator_override/)
    end

    it "rejects a fixture whose price fails LlmModelPrice validation" do
      bad_path = Rails.root.join("tmp/invalid-price-fixture.json")
      File.write(bad_path, mixed_component_fixture do |payload|
        payload["models"].first["prices"].first["input_price"] = "-1"
      end)

      expect { described_class.call(path: bad_path, reviewed_by: reviewer) }
        .to raise_error(ArgumentError, /invalid price row for openai\/first.*Input price/)
    end

    it "rejects a fixture carrying a non-numeric benchmark score" do
      bad_path = Rails.root.join("tmp/invalid-score-fixture.json")
      File.write(bad_path, mixed_component_fixture do |payload|
        payload["models"].first["benchmarks"] = [ { "evaluated_model" => "openai/first", "score" => "not-a-score" } ]
      end)

      expect { described_class.call(path: bad_path, reviewed_by: reviewer) }
        .to raise_error(ArgumentError, /no numeric score for openai\/first/)
    end

    it "leaves an existing catalog row untouched and attaches evidence to it instead" do
      existing = create(:llm_model, model_id: "google/gemini-helium", provider: "google",
        catalog_source: "seeded", active: true, tier: "mid", capability_score: 8.0)

      described_class.call(path: fixture_path, reviewed_by: reviewer)

      existing.reload
      expect(existing).to have_attributes(catalog_source: "seeded", active: true, tier: "mid", capability_score: 8.0)
      expect(existing.llm_model_prices.count).to eq(1)
      expect(LlmModel.where(catalog_source: "sample").count).to eq(4)
    end

    it "rejects a fixture missing required structure" do
      bad_path = Rails.root.join("tmp/bad-model-evidence-fixture.json")
      File.write(bad_path, JSON.generate({ "models" => [] }))

      expect { described_class.call(path: bad_path, reviewed_by: reviewer) }
        .to raise_error(ArgumentError, /missing observed_at/)
    end
  end

  def mixed_component_fixture
    payload = {
      "observed_at" => "2026-12-27T00:00:00.000Z",
      "route" => "openrouter",
      "benchmark" => { "name" => "Terminal-Bench", "version" => "4.1", "source" => "artificial_analysis" },
      "models" => [
        {
          "model_id" => "openai/first", "display_name" => "First", "provider" => "openai",
          "prices" => [ { "input_price" => "1.0", "output_price" => "5.0" } ]
        },
        {
          "model_id" => "openai/second", "display_name" => "Second", "provider" => "openai",
          "prices" => [ { "input_price" => "1.5", "cached_input_price" => "0.15", "output_price" => "7.5" } ]
        }
      ]
    }
    yield payload if block_given?
    JSON.generate(payload)
  end
end
