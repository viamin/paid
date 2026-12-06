# frozen_string_literal: true

# @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006
class CreateExecutionReservations < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    reference_indexes
    connection.transaction do
      create_table :execution_reservations, comment: "Scheduler-owned capacity promises and fenced admission; physical resource ownership remains separate." do |t|
        t.references :account, null: false, foreign_key: true, index: false
        t.references :project, null: false
        t.references :user, foreign_key: { on_delete: :nullify }
        t.references :agent_run, index: false
        t.references :review_dependency_build, index: false
        t.uuid :public_id, null: false, default: -> { "gen_random_uuid()" }
        t.string :kind, null: false
        t.string :capacity_class, null: false, default: "background"
        t.string :profile_name, null: false
        t.integer :profile_version, null: false
        t.integer :generation, null: false
        t.integer :priority, null: false, comment: "Comparable tier assigned by the existing scheduler policy, never by an arbitrary workload payload."
        t.string :container_host, null: false
        t.string :source_identity, null: false
        t.string :idempotency_key, null: false
        t.bigint :cpu_quota, null: false
        t.bigint :memory_bytes, null: false
        t.bigint :disk_bytes, null: false
        t.integer :concurrency_units, null: false, default: 1
        t.integer :pids_limit, null: false
        t.integer :execution_timeout_seconds, null: false
        t.string :state, null: false, default: "requested"
        t.timestamp :requested_at, null: false
        t.timestamp :request_expires_at, null: false
        t.timestamp :admitted_at
        t.timestamp :started_at
        t.timestamp :execution_deadline_at
        t.timestamp :completed_at
        t.uuid :permit_nonce, null: false, default: -> { "gen_random_uuid()" }
        t.string :dispatch_job_id
        t.timestamp :last_dispatched_at
        t.string :defer_reason
        t.timestamp :cleanup_verified_at
        t.timestamps
      end

      add_index :execution_reservations, :public_id, unique: true
      add_index :execution_reservations, [:account_id, :idempotency_key], unique: true,
        name: "idx_execution_reservations_idempotency"
      add_index :execution_reservations, [:agent_run_id, :generation], unique: true,
        where: "agent_run_id IS NOT NULL", name: "idx_execution_reservations_agent_generation"
      add_index :execution_reservations, [:review_dependency_build_id, :generation], unique: true,
        where: "review_dependency_build_id IS NOT NULL", name: "idx_execution_reservations_image_generation"
      add_index :execution_reservations, [:container_host, :capacity_class], unique: true,
        where: "state = 'waiting'", name: "idx_execution_reservations_waiting_claim"
      add_index :execution_reservations, [:container_host, :priority, :requested_at],
        where: "state IN ('requested', 'waiting')", name: "idx_execution_reservations_pending_order"
      add_index :execution_reservations, [:state, :request_expires_at],
        name: "idx_execution_reservations_expiry"

      add_foreign_key :execution_reservations, :projects,
        column: [:project_id, :account_id], primary_key: [:id, :account_id],
        name: "fk_execution_reservations_project_scope", on_delete: :restrict
      add_foreign_key :execution_reservations, :agent_runs,
        column: [:agent_run_id, :project_id], primary_key: [:id, :project_id],
        name: "fk_execution_reservations_agent_scope", on_delete: :restrict
      add_foreign_key :execution_reservations, :review_dependency_builds,
        column: [:review_dependency_build_id, :project_id, :account_id], primary_key: [:id, :project_id, :account_id],
        name: "fk_execution_reservations_image_scope", on_delete: :restrict

      add_check_constraint :execution_reservations, <<~SQL.squish, name: "execution_reservations_typed_owner"
        (kind = 'agent_run' AND agent_run_id IS NOT NULL AND review_dependency_build_id IS NULL) OR
        (kind = 'review_dependency_image' AND review_dependency_build_id IS NOT NULL AND agent_run_id IS NULL)
      SQL
      add_check_constraint :execution_reservations,
        "capacity_class IN ('control_plane', 'interactive', 'background')",
        name: "execution_reservations_capacity_class"
      add_check_constraint :execution_reservations,
        "state IN ('requested', 'waiting', 'admitted', 'running', 'cleanup_pending', 'released', 'expired', 'cancelled')",
        name: "execution_reservations_state"
      add_check_constraint :execution_reservations, <<~SQL.squish, name: "execution_reservations_positive_profile"
        cpu_quota > 0 AND memory_bytes > 0 AND disk_bytes > 0 AND concurrency_units > 0 AND
        pids_limit > 0 AND execution_timeout_seconds > 0 AND profile_version > 0 AND generation > 0
      SQL
      add_check_constraint :execution_reservations, "request_expires_at > requested_at",
        name: "execution_reservations_finite_request"
      add_check_constraint :execution_reservations,
        "kind <> 'review_dependency_image' OR request_expires_at <= requested_at + INTERVAL '1 hour'",
        name: "execution_reservations_image_queue_bound"
      add_check_constraint :execution_reservations, <<~SQL.squish, name: "execution_reservations_running_deadline"
        state <> 'running' OR
        (started_at IS NOT NULL AND execution_deadline_at IS NOT NULL AND execution_deadline_at > started_at)
      SQL
      add_check_constraint :execution_reservations,
        "state NOT IN ('released', 'expired', 'cancelled') OR completed_at IS NOT NULL",
        name: "execution_reservations_terminal_time"

      safety_assured do
        execute "ALTER TABLE execution_reservations ENABLE ROW LEVEL SECURITY"
        execute "ALTER TABLE execution_reservations FORCE ROW LEVEL SECURITY"
        execute <<~SQL
          CREATE POLICY tenant_isolation ON execution_reservations FOR ALL
          USING (paid_tenant_bypass() OR account_id = paid_current_account_id())
          WITH CHECK (
            (paid_tenant_bypass() OR account_id = paid_current_account_id()) AND
            EXISTS (SELECT 1 FROM projects p WHERE p.id = execution_reservations.project_id AND p.account_id = execution_reservations.account_id) AND
            (user_id IS NULL OR EXISTS (SELECT 1 FROM users u WHERE u.id = execution_reservations.user_id AND u.account_id = execution_reservations.account_id)) AND
            (
              (kind = 'agent_run' AND EXISTS (
                SELECT 1 FROM agent_runs a WHERE a.id = execution_reservations.agent_run_id
                AND a.project_id = execution_reservations.project_id
              )) OR
              (kind = 'review_dependency_image' AND EXISTS (
                SELECT 1 FROM review_dependency_builds b WHERE b.id = execution_reservations.review_dependency_build_id
                AND b.project_id = execution_reservations.project_id AND b.account_id = execution_reservations.account_id
              ))
            )
          )
        SQL
      end
    end
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Keep admission ownership and audit history; stop new work through the rollout guard."
  end

  private

  def reference_indexes
    {
      projects: [:id, :account_id],
      agent_runs: [:id, :project_id],
      review_dependency_builds: [:id, :project_id, :account_id]
    }.each do |table, columns|
      add_index table, columns, unique: true, algorithm: :concurrently, if_not_exists: true,
        name: "idx_#{table}_execution_owner_identity"
    end
  end

end
