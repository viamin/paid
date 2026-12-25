# frozen_string_literal: true

class CreateTimeLimitRecoveryGrants < ActiveRecord::Migration[8.1]
  # @spec TIME-LIMIT-RECOVERY-001 TIME-LIMIT-RECOVERY-005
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
  end
end
