# frozen_string_literal: true

require "rails_helper"

RSpec.describe PgHeroOverviewRepair do
  # @spec ISSUE-REOPEN-REVIEW-006
  it "retains the reviewed acceptance requirement when recording fulfillment" do
    repair = described_class.create!(project: create(:project), database: "primary",
      repair_key: "slow-primary", title: "Measure the query plan")
    repair.record_pending_acceptance!(requirement: "Compare query plans", source: "owner comment 123")

    repair.record_acceptance!(kind: "measurement", reference: "report/query-plan")

    expect(repair.reload.acceptance_evidence).to include(
      "status" => "satisfied", "requirement" => "Compare query plans",
      "source" => "owner comment 123", "reference" => "report/query-plan")
  end
end
