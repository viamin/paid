# frozen_string_literal: true

class CreateDesignDeliveryAuthorizations < ActiveRecord::Migration[8.1]
  def change
    create_table :design_delivery_authorizations, comment: "One-time owner approval and delegated delivery of an exact design revision." do |t|
      t.references :account, null: false, foreign_key: true
      t.references :project, null: false, foreign_key: true
      t.references :issue, null: false, foreign_key: true
      t.references :pull_request, null: false, foreign_key: { to_table: :issues }
      t.references :authorized_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :repository, null: false
      t.bigint :repository_id, null: false
      t.string :head_sha, limit: 40, null: false
      t.string :intent_revision, null: false
      t.jsonb :criteria, null: false, default: []
      t.string :merged_sha, limit: 40
      t.datetime :revoked_at
      t.datetime :completed_at
      t.string :last_outcome
      t.timestamps
    end
    add_index :design_delivery_authorizations, :issue_id, unique: true,
      where: "revoked_at IS NULL", name: "index_design_delivery_active_issue"
    add_index :design_delivery_authorizations, :pull_request_id, unique: true,
      where: "revoked_at IS NULL", name: "index_design_delivery_active_pr"
    reversible do |dir|
      dir.up do
        safety_assured do
          execute <<~SQL
            ALTER TABLE design_delivery_authorizations ENABLE ROW LEVEL SECURITY;
            ALTER TABLE design_delivery_authorizations FORCE ROW LEVEL SECURITY;
            CREATE POLICY tenant_isolation ON design_delivery_authorizations
              USING (paid_tenant_bypass() OR account_id = paid_current_account_id())
              WITH CHECK (paid_tenant_bypass() OR (
                account_id = paid_current_account_id()
                AND EXISTS (SELECT 1 FROM projects WHERE projects.id = project_id AND projects.account_id = paid_current_account_id())
                AND EXISTS (SELECT 1 FROM issues WHERE issues.id = issue_id AND issues.project_id = design_delivery_authorizations.project_id)
                AND EXISTS (SELECT 1 FROM issues WHERE issues.id = pull_request_id AND issues.project_id = design_delivery_authorizations.project_id)
                AND (authorized_by_id IS NULL OR EXISTS (SELECT 1 FROM users WHERE users.id = authorized_by_id AND users.account_id = paid_current_account_id()))
              ));
          SQL
        end
      end
    end
  end
end
