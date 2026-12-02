# frozen_string_literal: true

# @spec RAILS-CONTROL-PLANE-043
class AddRecoveryEvidenceToPgHeroOverviewFindings < ActiveRecord::Migration[8.1]
  PENDING_ACCEPTANCE = {
    "status" => "pending",
    "requirement" => "Record explicit repair acceptance before automatic closure."
  }.freeze

  def change
    add_column :pghero_overview_findings, :recovery_evidence, :jsonb, null: false, default: {},
      comment: "Fresh slow-query recovery or recurrence confirmations."
    add_column :pghero_overview_repairs, :acceptance_evidence, :jsonb, null: false, default: PENDING_ACCEPTANCE,
      comment: "Recorded explicit acceptance required before automatic repair closure."
  end
end
