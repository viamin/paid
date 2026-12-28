# frozen_string_literal: true

# @spec MODEL-EVIDENCE-001
class CreateLlmModelPrices < ActiveRecord::Migration[8.1]
  def up
    create_table :llm_model_prices,
      comment: "Versioned model price observations. One row per model, route, source, and observation time; historical rows are never rewritten." do |t|
      t.references :llm_model, null: false, foreign_key: { on_delete: :cascade }
      t.string :route, null: false, limit: 20, comment: "Where the price applies: openrouter, direct, or subscription."
      t.string :billing_kind, null: false, limit: 30, comment: "api, free, subscription_quota, or overage."
      t.string :currency, null: false, limit: 10, default: "USD"
      t.string :units, null: false, limit: 40, default: "per_million_tokens", comment: "What the price columns are denominated in."
      t.decimal :input_price, precision: 12, scale: 6, comment: "NIL means the component price is missing (unknown); 0 is an observed zero."
      t.decimal :cached_input_price, precision: 12, scale: 6, comment: "Price for cached input tokens under the same conditions."
      t.decimal :output_price, precision: 12, scale: 6
      t.jsonb :pricing_conditions, null: false, default: {}, comment: "Published conditions the prices apply under (e.g. the raw upstream pricing fragment)."
      t.string :source, null: false, limit: 40, comment: "Where the observation came from: openrouter_sync, sample_import, operator, ..."
      t.datetime :observed_at, null: false, comment: "When the price was observed/synced."
      t.datetime :expires_at, comment: "Optional expiry carried from the upstream publication."
      t.boolean :operator_override, null: false, default: false, comment: "When true, scheduled sync must not update this row."
      t.string :retention_restriction, limit: 60, comment: "Data-retention constraint the price's route is subject to, e.g. zero_data_retention."
      t.timestamps
    end

    add_index :llm_model_prices, %i[llm_model_id route source observed_at],
      unique: true, name: "index_llm_model_prices_evidence_identity"
    add_index :llm_model_prices, %i[llm_model_id route observed_at],
      name: "index_llm_model_prices_on_model_route_observed_at"
    add_check_constraint :llm_model_prices, "route IN ('openrouter', 'direct', 'subscription')", name: "llm_model_prices_route"
    add_check_constraint :llm_model_prices, "billing_kind IN ('api', 'free', 'subscription_quota', 'overage')", name: "llm_model_prices_billing_kind"
    add_check_constraint :llm_model_prices, "(input_price IS NULL OR input_price >= 0) AND (cached_input_price IS NULL OR cached_input_price >= 0) AND (output_price IS NULL OR output_price >= 0)", name: "llm_model_prices_nonnegative"
  end

  def down
    drop_table :llm_model_prices
  end
end
