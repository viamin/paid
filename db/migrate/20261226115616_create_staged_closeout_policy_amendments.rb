# frozen_string_literal: true

class CreateStagedCloseoutPolicyAmendments < ActiveRecord::Migration[8.1]
  def up
    create_table :staged_closeout_policy_amendments do |t|
      t.references :account, null: false, foreign_key: true
      t.references :project, null: false, foreign_key: true
      t.references :staged_closeout_mapping, null: false, foreign_key: true, index: { name: "index_closeout_policy_amendments_on_mapping" }
      t.references :reviewed_by, null: false, foreign_key: { to_table: :users }
      t.jsonb :retry_policy, null: false
      t.datetime :reviewed_at, null: false
      t.timestamps
    end
    add_index :staged_closeout_policy_amendments, [ :staged_closeout_mapping_id, :id ], name: "index_closeout_policy_amendments_latest"
    safety_assured do
      execute "ALTER TABLE staged_closeout_policy_amendments ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE staged_closeout_policy_amendments FORCE ROW LEVEL SECURITY"
      execute <<~SQL
        CREATE POLICY tenant_isolation ON staged_closeout_policy_amendments
          AS PERMISSIVE FOR ALL
          USING (paid_tenant_bypass() OR (
            staged_closeout_policy_amendments.account_id = paid_current_account_id()
            AND EXISTS (SELECT 1 FROM projects WHERE projects.id = staged_closeout_policy_amendments.project_id AND projects.account_id = paid_current_account_id())
            AND EXISTS (SELECT 1 FROM staged_closeout_mappings WHERE staged_closeout_mappings.id = staged_closeout_policy_amendments.staged_closeout_mapping_id AND staged_closeout_mappings.project_id = staged_closeout_policy_amendments.project_id AND staged_closeout_mappings.account_id = paid_current_account_id())
            AND EXISTS (SELECT 1 FROM users WHERE users.id = staged_closeout_policy_amendments.reviewed_by_id AND users.account_id = paid_current_account_id())
          ))
          WITH CHECK (paid_tenant_bypass() OR (
            staged_closeout_policy_amendments.account_id = paid_current_account_id()
            AND EXISTS (SELECT 1 FROM projects WHERE projects.id = staged_closeout_policy_amendments.project_id AND projects.account_id = paid_current_account_id())
            AND EXISTS (SELECT 1 FROM staged_closeout_mappings WHERE staged_closeout_mappings.id = staged_closeout_policy_amendments.staged_closeout_mapping_id AND staged_closeout_mappings.project_id = staged_closeout_policy_amendments.project_id AND staged_closeout_mappings.account_id = paid_current_account_id())
            AND EXISTS (SELECT 1 FROM users WHERE users.id = staged_closeout_policy_amendments.reviewed_by_id AND users.account_id = paid_current_account_id())
          ))
      SQL
    end
  end

  def down
    safety_assured do
      execute "DROP POLICY IF EXISTS tenant_isolation ON staged_closeout_policy_amendments"
      execute "ALTER TABLE staged_closeout_policy_amendments NO FORCE ROW LEVEL SECURITY"
      execute "ALTER TABLE staged_closeout_policy_amendments DISABLE ROW LEVEL SECURITY"
    end
    drop_table :staged_closeout_policy_amendments
  end
end
