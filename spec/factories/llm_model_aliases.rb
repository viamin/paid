# frozen_string_literal: true

FactoryBot.define do
  factory :llm_model_alias do
    sequence(:alias_name) { |n| "alias-model-#{n}" }
    association :llm_model
    source { "sample_import" }
    effective_from { Time.utc(2026, 12, 27) }

    trait :closed do
      effective_to { effective_from + 30.days }
    end
  end
end
