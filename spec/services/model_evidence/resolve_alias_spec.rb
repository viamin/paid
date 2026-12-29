# frozen_string_literal: true

require "rails_helper"

# @spec MODEL-EVIDENCE-005
RSpec.describe ModelEvidence::ResolveAlias do
  let(:as_of) { Time.utc(2026, 12, 27) }

  around do |example|
    travel_to(as_of) { example.run }
  end

  describe ".call" do
    it "returns the mapping effective at the as-of time" do
      current = create(:llm_model_alias, alias_name: "gemini-helium", effective_from: 30.days.ago)
      create(:llm_model_alias, alias_name: "gemini-helium", effective_from: 1.day.from_now)

      expect(described_class.call(alias_name: "gemini-helium", as_of: as_of)).to eq(current)
    end

    it "returns the newest mapping when several are effective" do
      create(:llm_model_alias, alias_name: "gemini-helium", effective_from: 60.days.ago)
      newest = create(:llm_model_alias, alias_name: "gemini-helium", effective_from: 2.days.ago)

      expect(described_class.call(alias_name: "gemini-helium", as_of: as_of)).to eq(newest)
    end

    it "returns nil for an unknown alias" do
      expect(described_class.call(alias_name: "no-such-alias", as_of: Time.current)).to be_nil
    end

    it "returns nil for a blank alias name" do
      expect(described_class.call(alias_name: nil, as_of: Time.current)).to be_nil
      expect(described_class.call(alias_name: "", as_of: Time.current)).to be_nil
    end

    it "returns nil before any mapping is effective" do
      create(:llm_model_alias, alias_name: "future-alias", effective_from: 1.day.from_now)

      expect(described_class.call(alias_name: "future-alias", as_of: Time.current)).to be_nil
    end
  end
end
