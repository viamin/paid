# frozen_string_literal: true

FactoryBot.define do
  factory :llm_model_price do
    association :llm_model
    route { "openrouter" }
    billing_kind { "api" }
    currency { "USD" }
    units { "per_million_tokens" }
    input_price { 1.5 }
    cached_input_price { 0.15 }
    output_price { 7.5 }
    source { "sample_import" }
    observed_at { Time.utc(2026, 12, 27) }
    operator_override { false }

    trait :free do
      billing_kind { "free" }
      input_price { 0 }
      cached_input_price { 0 }
      output_price { 0 }
    end

    trait :subscription_quota do
      route { "subscription" }
      billing_kind { "subscription_quota" }
      input_price { nil }
      cached_input_price { nil }
      output_price { nil }
      pricing_conditions { { "included" => "subscription quota usage" } }
    end

    trait :overage do
      route { "subscription" }
      billing_kind { "overage" }
      cached_input_price { nil }
    end

    trait :operator_pinned do
      operator_override { true }
      source { "operator" }
    end

    trait :expired do
      expires_at { observed_at + 1.day }
    end

    trait :retention_restricted do
      retention_restriction { "zero_data_retention" }
    end
  end
end
