# frozen_string_literal: true

require "rails_helper"

# @spec MODEL-EVIDENCE-001
RSpec.describe LlmModelPrice do
  describe "validations" do
    it { is_expected.to validate_presence_of(:currency) }
    it { is_expected.to validate_presence_of(:units) }
    it { is_expected.to validate_presence_of(:source) }
    it { is_expected.to validate_presence_of(:observed_at) }
    it { is_expected.to validate_inclusion_of(:route).in_array(described_class::ROUTES) }
    it { is_expected.to validate_inclusion_of(:billing_kind).in_array(described_class::BILLING_KINDS) }
  end

  describe "associations" do
    it { is_expected.to belong_to(:llm_model) }
  end

  describe "zero versus missing prices" do
    it "keeps a nil component missing and a 0 component an observed zero" do
      row = create(:llm_model_price, input_price: 0, cached_input_price: nil, output_price: 0)

      expect(row.reload.input_price).to eq(0)
      expect(row.cached_input_price).to be_nil
      expect(row.output_price).to eq(0)
    end

    it "rejects negative prices" do
      row = build(:llm_model_price, input_price: -1)

      expect(row).not_to be_valid
      expect(row.errors[:input_price]).to be_present
    end
  end

  describe "billing kinds" do
    it "accepts an api row with every price component missing as recorded incomplete evidence" do
      row = build(:llm_model_price, billing_kind: "api", input_price: nil, cached_input_price: nil, output_price: nil)

      expect(row).to be_valid
      expect(row.cash?).to be(true)
    end

    it "rejects a free row that charges anything" do
      expect(build(:llm_model_price, :free, output_price: 0.01)).not_to be_valid
    end

    it "accepts a free row with observed zeros and a missing cached component" do
      expect(build(:llm_model_price, :free, cached_input_price: nil)).to be_valid
    end

    it "rejects a subscription quota row carrying a cash rate" do
      expect(build(:llm_model_price, :subscription_quota, output_price: 5)).not_to be_valid
    end

    it "accepts an overage row with per-token rates" do
      expect(build(:llm_model_price, :overage)).to be_valid
    end
  end

  describe "#expired?" do
    it "is expired once expires_at passes" do
      as_of = Time.utc(2026, 12, 28)
      row = build(:llm_model_price, observed_at: Time.utc(2026, 12, 20), expires_at: Time.utc(2026, 12, 21))

      expect(row.expired?(as_of)).to be(true)
    end

    it "is not expired without an expiry" do
      expect(build(:llm_model_price).expired?).to be(false)
    end
  end
end
