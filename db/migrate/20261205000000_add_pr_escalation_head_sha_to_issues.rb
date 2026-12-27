# frozen_string_literal: true

# @spec PR-ESCALATION-033
class AddPrEscalationHeadShaToIssues < ActiveRecord::Migration[8.1]
  def change
    add_column :issues, :pr_escalation_head_sha, :string, limit: 40,
      comment: "PR HEAD SHA at escalation. A draft restart requires trusted transition evidence for this escalation revision."
  end
end
