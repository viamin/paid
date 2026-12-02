# frozen_string_literal: true

# @spec RAILS-CONTROL-PLANE-043
class AddRecoveryEvidenceToPgHeroOverviewFindings < ActiveRecord::Migration[8.1]
  NO_ACCEPTANCE_REQUIRED = { "status" => "not_required" }.freeze

  def change
    add_column :pghero_overview_findings, :recovery_evidence, :jsonb, null: false, default: {},
      comment: "Fresh slow-query recovery or recurrence confirmations."
    add_column :pghero_overview_repairs, :acceptance_evidence, :jsonb, null: false, default: NO_ACCEPTANCE_REQUIRED,
      comment: "Explicit repair acceptance requirement and evidence, when required."
  end
end
