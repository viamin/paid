# frozen_string_literal: true

FactoryBot.define do
  factory :model_benchmark_result do
    association :llm_model
    benchmark_name { "Terminal-Bench" }
    benchmark_version { "4.1" }
    source { "artificial_analysis" }
    evaluated_model { llm_model.model_id }
    effort { "high" }
    test_conditions { "Agentic coding harness, no scaffolding" }
    score { 58.6 }
    evaluated_at { Time.utc(2026, 12, 27) }

    trait :medium_effort do
      effort { "medium" }
      score { 39.4 }
    end

    trait :unreviewed do
      reviewed_by { nil }
      reviewed_at { nil }
    end

    trait :conflicting_version do
      benchmark_version { "4.2" }
    end
  end
end
