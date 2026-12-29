# frozen_string_literal: true

require "rails_helper"

# @spec MODEL-EVIDENCE-005
RSpec.describe LlmModelAlias do
  describe "associations" do
    it { is_expected.to belong_to(:llm_model) }
  end

  describe "validations" do
    it { is_expected.to validate_presence_of(:alias_name) }
    it { is_expected.to validate_presence_of(:source) }
    it { is_expected.to validate_presence_of(:effective_from) }

    it "rejects an inverted effective window" do
      from = Time.utc(2026, 12, 27)
      expect(build(:llm_model_alias, effective_from: from, effective_to: from - 1.day)).not_to be_valid
    end
  end

  describe "evidence identity" do
    it "rejects two mappings for the same alias starting at the same time" do
      alias_row = create(:llm_model_alias)

      expect { create(:llm_model_alias, alias_name: alias_row.alias_name, effective_from: alias_row.effective_from) }
        .to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  describe ".effective_at" do
    it "returns the mapping covering the as-of time, newest first" do
      alias_name = "gemini-helium"
      early = create(:llm_model_alias, alias_name: alias_name, effective_from: 10.days.ago)
      current = create(:llm_model_alias, alias_name: alias_name, effective_from: 2.days.ago)
      create(:llm_model_alias, alias_name: alias_name, effective_from: 1.day.from_now)

      expect(described_class.by_name(alias_name).effective_at(Time.current).first).to eq(current)
      expect(described_class.by_name(alias_name).effective_at(5.days.ago).first).to eq(early)
    end

    it "skips a mapping whose window has closed" do
      alias_name = "closed-alias"
      historical = create(:llm_model_alias, alias_name: alias_name, effective_from: 30.days.ago, effective_to: 10.days.ago)
      successor = create(:llm_model_alias, alias_name: alias_name, effective_from: 5.days.ago)

      expect(described_class.by_name(alias_name).effective_at(20.days.ago)).to contain_exactly(historical)
      expect(described_class.by_name(alias_name).effective_at(7.days.ago)).to be_empty
      expect(described_class.by_name(alias_name).effective_at(Time.current)).to contain_exactly(successor)
    end
  end
end
