# frozen_string_literal: true

require "rails_helper"

# @spec MODEL-EVIDENCE-003
RSpec.describe ModelBenchmarkResult do
  describe "associations" do
    it { is_expected.to belong_to(:llm_model) }
    it { is_expected.to belong_to(:reviewed_by).class_name("User").optional }
  end

  describe "validations" do
    it { is_expected.to validate_presence_of(:benchmark_name) }
    it { is_expected.to validate_presence_of(:benchmark_version) }
    it { is_expected.to validate_presence_of(:source) }
    it { is_expected.to validate_presence_of(:evaluated_model) }
    it { is_expected.to validate_presence_of(:score) }
    it { is_expected.to validate_presence_of(:evaluated_at) }

    it "rejects scores outside the benchmark percentage range" do
      expect(build(:model_benchmark_result, score: 100.5)).not_to be_valid
      expect(build(:model_benchmark_result, score: -1)).not_to be_valid
      expect(build(:model_benchmark_result, score: 0)).to be_valid
      expect(build(:model_benchmark_result, score: 100)).to be_valid
    end

    it "allows a nil effort for benchmarks without an effort dimension" do
      expect(build(:model_benchmark_result, effort: nil)).to be_valid
    end
  end

  describe "#reviewed?" do
    it "is true once a review is recorded" do
      reviewed = create(:model_benchmark_result, reviewed_at: Time.current)
      unreviewed = create(:model_benchmark_result, :unreviewed)

      expect(reviewed).to be_reviewed
      expect(unreviewed).not_to be_reviewed
    end
  end

  describe "evidence identity" do
    it "rejects a duplicate evidence identity while allowing another version, effort, or date" do
      row = create(:model_benchmark_result)

      expect { create(:model_benchmark_result, llm_model: row.llm_model, evaluated_model: row.evaluated_model, evaluated_at: row.evaluated_at) }
        .to raise_error(ActiveRecord::RecordNotUnique)

      expect(build(:model_benchmark_result, llm_model: row.llm_model, evaluated_model: row.evaluated_model, benchmark_version: "4.2")).to be_valid
      expect(build(:model_benchmark_result, llm_model: row.llm_model, evaluated_model: row.evaluated_model, effort: "medium")).to be_valid
      expect(build(:model_benchmark_result, llm_model: row.llm_model, evaluated_model: row.evaluated_model, evaluated_at: row.evaluated_at + 1.day)).to be_valid
    end
  end

  describe ".for_as_of and .for_effort" do
    it "filters to rows evaluated at or before the as-of time and the requested effort" do
      model = create(:llm_model)
      recent = create(:model_benchmark_result, llm_model: model, effort: "high", evaluated_at: 1.day.ago)
      create(:model_benchmark_result, llm_model: model, effort: "medium", evaluated_at: 2.days.ago)
      create(:model_benchmark_result, llm_model: model, effort: "high", evaluated_at: 1.day.from_now)

      expect(described_class.for_as_of(Time.current).for_effort("high")).to contain_exactly(recent)
    end
  end
end
