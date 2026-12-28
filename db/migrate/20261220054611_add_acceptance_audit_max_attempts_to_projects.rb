# frozen_string_literal: true

# @spec PARTIAL-CLOSEOUT-CONFIG-001
class AddAcceptanceAuditMaxAttemptsToProjects < ActiveRecord::Migration[8.1]
  def change
    add_column :projects, :acceptance_audit_max_attempts, :integer,
      comment: "Optional total acceptance-audit attempt limit per issue and closeout-evidence revision; nil uses the default of five."
  end
end
