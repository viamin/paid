# frozen_string_literal: true

require "rails_helper"

# @spec MODEL-EVIDENCE-002
RSpec.describe ModelEvidence::OpenRouterPriceSync do
  let(:observed_at) { Time.utc(2026, 12, 27, 12, 0, 0) }

  describe ".call" do
    it "records a versioned price row for a catalog model with per-token prices converted to per-million units" do
      model = create(:llm_model, model_id: "openai/paid-model", provider: "openai")

      described_class.call(payloads: paid_payload("openai/paid-model"), observed_at: observed_at)

      row = model.llm_model_prices.sole
      expect(row).to have_attributes(
        route: "openrouter",
        billing_kind: "api",
        source: "openrouter_sync",
        currency: "USD",
        units: "per_million_tokens",
        input_price: 1.5,
        output_price: 10.0,
        observed_at: observed_at
      )
      expect(row.pricing_conditions).to include("upstream_pricing" => { "prompt" => "0.0000015", "completion" => "0.00001", "cache_read" => "0.0000002" })
    end

    it "distinguishes an observed zero, a missing component, and an unavailable marker" do
      model = create(:llm_model, model_id: "google/mixed-pricing", provider: "google")

      described_class.call(payloads: [ payload("google/mixed-pricing", "prompt" => "0", "completion" => "0.000004", "cache_read" => "-1") ],
        observed_at: observed_at)

      row = model.llm_model_prices.sole
      expect(row.input_price).to eq(0)
      expect(row.cached_input_price).to be_nil
      expect(row.output_price).to eq(4.0)
      expect(row.billing_kind).to eq("api")
    end

    it "records free routes as observed zeros with billing kind free" do
      model = create(:llm_model, model_id: "deepseek/deepseek-v4-flash:free", provider: "deepseek")

      described_class.call(payloads: [ payload("deepseek/deepseek-v4-flash:free", "prompt" => "0", "completion" => "0", "cache_read" => "0") ],
        observed_at: observed_at)

      expect(model.llm_model_prices.sole).to have_attributes(billing_kind: "free", input_price: 0, cached_input_price: 0, output_price: 0)
    end

    it "records a free route when its cached-input price is missing" do
      model = create(:llm_model, model_id: "deepseek/free-without-cache-price", provider: "deepseek")

      described_class.call(payloads: [ payload("deepseek/free-without-cache-price", "prompt" => "0", "completion" => "0") ], observed_at: observed_at)

      expect(model.llm_model_prices.sole).to have_attributes(billing_kind: "free", cached_input_price: nil)
    end

    it "keeps a route with charged cached input as API evidence" do
      model = create(:llm_model, model_id: "deepseek/cached-input-charge", provider: "deepseek")

      described_class.call(payloads: [ payload("deepseek/cached-input-charge", "prompt" => "0", "completion" => "0", "cache_read" => "0.0000001") ],
        observed_at: observed_at)

      expect(model.llm_model_prices.sole).to have_attributes(billing_kind: "api", cached_input_price: 0.1)
    end

    it "records a model whose prices are entirely missing as incomplete evidence, not as zero" do
      model = create(:llm_model, model_id: "weird/no-prices", provider: "openrouter")

      described_class.call(payloads: [ { "id" => "weird/no-prices" } ], observed_at: observed_at)

      row = model.llm_model_prices.sole
      expect(row.billing_kind).to eq("api")
      expect(row.input_price).to be_nil
      expect(row.output_price).to be_nil
    end

    it "carries OpenRouter expiration dates as row expiry" do
      model = create(:llm_model, model_id: "moonshotai/temporary", provider: "moonshotai")
      payloads = [ payload("moonshotai/temporary", "prompt" => "0.000001", "completion" => "0.000002").merge("expiration_date" => "2027-01-15T00:00:00Z") ]

      described_class.call(payloads: payloads, observed_at: observed_at)

      expect(model.llm_model_prices.sole.expires_at).to eq(Time.zone.parse("2027-01-15T00:00:00Z"))
    end

    it "never creates a catalog row for an OpenRouter model that is not catalogued" do
      described_class.call(payloads: paid_payload("anthropic/not-in-catalog"), observed_at: observed_at)

      expect(LlmModel.find_by(model_id: "anthropic/not-in-catalog")).to be_nil
      expect(LlmModelPrice.count).to eq(0)
    end

    it "is idempotent for a repeated run at the same observation time" do
      model = create(:llm_model, model_id: "openai/paid-model", provider: "openai")

      described_class.call(payloads: paid_payload("openai/paid-model"), observed_at: observed_at)
      expect {
        described_class.call(payloads: paid_payload("openai/paid-model"), observed_at: observed_at)
      }.not_to change(LlmModelPrice, :count)

      expect(model.llm_model_prices.sole.input_price).to eq(1.5)
    end

    it "appends a new version row when a later run observes different rates" do
      model = create(:llm_model, model_id: "openai/paid-model", provider: "openai")

      described_class.call(payloads: paid_payload("openai/paid-model"), observed_at: observed_at)
      described_class.call(payloads: [ payload("openai/paid-model", "prompt" => "0.000002", "completion" => "0.000012") ],
        observed_at: observed_at + 1.day)

      expect(model.llm_model_prices.count).to eq(2)
      expect(ModelEvidence::PriceEvidence.for(model: model, route: "openrouter", as_of: observed_at + 1.day).row.input_price).to eq(2.0)
    end

    describe "operator overrides and retention restrictions" do
      it "leaves an operator-pinned row untouched by a later run with the same identity" do
        model = create(:llm_model, model_id: "openai/paid-model", provider: "openai")
        create(:llm_model_price, :operator_pinned, llm_model: model, route: "openrouter", source: "openrouter_sync",
          observed_at: observed_at, input_price: 3.0, cached_input_price: nil, output_price: 12.0)

        described_class.call(payloads: paid_payload("openai/paid-model"), observed_at: observed_at)

        expect(model.llm_model_prices.sole).to have_attributes(input_price: 3.0, output_price: 12.0, operator_override: true)
      end

      it "preserves an existing retention restriction when updating the same evidence identity" do
        model = create(:llm_model, model_id: "openai/paid-model", provider: "openai")
        create(:llm_model_price, :retention_restricted, llm_model: model, route: "openrouter", source: "openrouter_sync",
          observed_at: observed_at, input_price: 9.0, output_price: 30.0, cached_input_price: nil)

        described_class.call(payloads: paid_payload("openai/paid-model"), observed_at: observed_at)

        row = model.llm_model_prices.sole
        expect(row.input_price).to eq(1.5)
        expect(row.retention_restriction).to eq("zero_data_retention")
      end
    end
  end

  def paid_payload(model_id)
    [ payload(model_id, "prompt" => "0.0000015", "completion" => "0.00001", "cache_read" => "0.0000002") ]
  end

  def payload(model_id, prices)
    { "id" => model_id, "pricing" => prices }
  end
end
