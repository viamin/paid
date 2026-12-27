# frozen_string_literal: true

class CreateTimeLimitRecoveryGrants < ActiveRecord::Migration[8.1]
  # @spec TIME-LIMIT-RECOVERY-001 TIME-LIMIT-RECOVERY-005 POSTGRESQL-PERSISTENCE-001 POSTGRESQL-PERSISTENCE-055
  def change
    create_table :time_limit_recovery_grants do |t|
      t.references :account, null: false, foreign_key: true
      t.references :project, null: false, foreign_key: true
      t.references :issue, null: false, foreign_key: true
      t.references :agent_run, foreign_key: true, comment: "The time-limit-stopped run this decision inspected; absent when no stop exists yet."
      t.references :granted_by, null: false, foreign_key: { to_table: :users }
      t.references :successor_agent_run, foreign_key: { to_table: :agent_runs }, comment: "The fresh attempt created when status is granted."
      t.string :status, null: false, comment: "granted or refused"
      t.string :reason, comment: "Refusal reason code; blank when granted."
      t.jsonb :evidence, null: false, default: {}, comment: "Inspected workspace, commit, PR, ownership, and budget evidence at decision time."
      t.timestamps
    end

    add_index :time_limit_recovery_grants, [ :issue_id, :status ]
    # One consumed allowance per issue, ever: a second timeout, duplicate
    # request, or queue sweep cannot mint another grant once one is granted.
    add_index :time_limit_recovery_grants, :issue_id, unique: true,
      where: "((status)::text = 'granted')", name: "index_time_limit_recovery_grants_one_per_issue"

    reversible do |direction|
      direction.up { enable_row_level_security }
      direction.down { disable_row_level_security }
    end
  end

  private

  def enable_row_level_security
    safety_assured do
      execute <<~SQL
        ALTER TABLE time_limit_recovery_grants ENABLE ROW LEVEL SECURITY;
        ALTER TABLE time_limit_recovery_grants FORCE ROW LEVEL SECURITY;
        CREATE POLICY tenant_isolation ON time_limit_recovery_grants
          AS PERMISSIVE FOR ALL
          USING (paid_tenant_bypass() OR account_id = paid_current_account_id())
          WITH CHECK (paid_tenant_bypass() OR account_id = paid_current_account_id());
      SQL
    end
  end

  def disable_row_level_security
    safety_assured do
      execute "DROP POLICY IF EXISTS tenant_isolation ON time_limit_recovery_grants"
      execute "ALTER TABLE time_limit_recovery_grants NO FORCE ROW LEVEL SECURITY"
      execute "ALTER TABLE time_limit_recovery_grants DISABLE ROW LEVEL SECURITY"
    end
  end
end
