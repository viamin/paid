# frozen_string_literal: true

class AddPlatformDefectRoutingToExceptionIncidents < ActiveRecord::Migration[8.1]
  TRANSFERRED_AIDP_ISSUES = {
    643 => 6055,
    648 => 6056,
    656 => 6003
  }.freeze

  def up
    safety_assured do
      add_reference :accounts, :platform_defect_project,
        foreign_key: { to_table: :projects, on_delete: :nullify },
        null: true,
        comment: "Tenant-authorized repository for Paid control-plane defect filing."
      add_reference :exception_incidents, :filing_project,
        foreign_key: { to_table: :projects, on_delete: :nullify },
        null: true,
        comment: "Repository owning remediation; affected project remains project_id."
    end

    Account.reset_column_information
    ExceptionIncident.reset_column_information
    with_tenant_bypass do
      ExceptionIncident.where.not(project_id: nil).update_all("filing_project_id = project_id")
      reconcile_authorized_paid_transfers!
    end
  end

  def down
    safety_assured do
      remove_reference :exception_incidents, :filing_project, foreign_key: { to_table: :projects }
      remove_reference :accounts, :platform_defect_project, foreign_key: { to_table: :projects }
    end
  end

  private

  def with_tenant_bypass(&)
    ActiveRecord::Base.transaction do
      safety_assured { execute("SET LOCAL paid.bypass_tenant_rls = 'true'") }
      yield
    end
  end

  def reconcile_authorized_paid_transfers!
    ExceptionIncident.includes(:project).find_each do |incident|
      destination_number = TRANSFERRED_AIDP_ISSUES[incident.github_issue_number]
      next unless destination_number
      next unless incident.project&.full_name == "viamin/aidp"

      destination = Project.find_by(account_id: incident.account_id, owner: "viamin", repo: "paid")
      next unless destination

      incident.update_columns(
        filing_project_id: destination.id,
        github_issue_url: "https://github.com/viamin/paid/issues/#{destination_number}",
        github_issue_number: destination_number,
        action_taken: "issue_filed"
      )
      Account.where(id: incident.account_id, platform_defect_project_id: nil)
        .update_all(platform_defect_project_id: destination.id)
    end
  end
end
