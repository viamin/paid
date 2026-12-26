# frozen_string_literal: true

class AddIssueCohortsToAbTests < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_column :ab_tests, :assignment_unit, :string, default: "agent_run", null: false, if_not_exists: true
    add_column :ab_tests, :observation_window_days, :integer, default: 14, null: false, if_not_exists: true
    add_column :ab_test_variants, :repair_prompt_version_id, :bigint, if_not_exists: true
    add_index :ab_test_variants, :repair_prompt_version_id, algorithm: :concurrently, if_not_exists: true
    add_foreign_key :ab_test_variants, :prompt_versions, column: :repair_prompt_version_id, validate: false, if_not_exists: true
    validate_foreign_key :ab_test_variants, :prompt_versions, column: :repair_prompt_version_id
    add_check_constraint :ab_tests, "assignment_unit IN ('agent_run', 'issue')", name: "ab_tests_assignment_unit", validate: false unless check_constraint_exists?(:ab_tests, name: "ab_tests_assignment_unit")
    add_check_constraint :ab_tests, "observation_window_days BETWEEN 1 AND 90", name: "ab_tests_observation_window", validate: false unless check_constraint_exists?(:ab_tests, name: "ab_tests_observation_window")
    validate_check_constraint :ab_tests, name: "ab_tests_assignment_unit"
    validate_check_constraint :ab_tests, name: "ab_tests_observation_window"
    unless table_exists?(:ab_test_cohorts)
      create_table :ab_test_cohorts do |t|
      t.references :ab_test, null: false, foreign_key: true
      t.references :ab_test_variant, null: false, foreign_key: true
      t.references :issue, null: false, foreign_key: true
      t.datetime :enrolled_at, null: false
      t.datetime :observation_ends_at, null: false
      t.timestamps
      end
    end
    add_index :ab_test_cohorts, %i[ab_test_id issue_id], unique: true, algorithm: :concurrently, if_not_exists: true
    add_column :ab_test_assignments, :ab_test_cohort_id, :bigint, if_not_exists: true
    add_index :ab_test_assignments, :ab_test_cohort_id, algorithm: :concurrently, if_not_exists: true
    add_foreign_key :ab_test_assignments, :ab_test_cohorts, validate: false, if_not_exists: true
    validate_foreign_key :ab_test_assignments, :ab_test_cohorts
    add_index :ab_test_variants, %i[id ab_test_id], unique: true, algorithm: :concurrently, if_not_exists: true, name: "idx_ab_variants_cohort_identity"
    add_foreign_key :ab_test_cohorts, :ab_test_variants,
      column: %i[ab_test_variant_id ab_test_id], primary_key: %i[id ab_test_id],
      name: "fk_ab_cohort_variant_identity", validate: false, if_not_exists: true
    validate_foreign_key :ab_test_cohorts, :ab_test_variants, column: %i[ab_test_variant_id ab_test_id], name: "fk_ab_cohort_variant_identity"
    add_index :ab_test_cohorts, %i[id ab_test_id ab_test_variant_id], unique: true, algorithm: :concurrently, if_not_exists: true, name: "idx_ab_cohorts_assignment_identity"
    add_foreign_key :ab_test_assignments, :ab_test_cohorts,
      column: %i[ab_test_cohort_id ab_test_id ab_test_variant_id], primary_key: %i[id ab_test_id ab_test_variant_id],
      name: "fk_ab_assignment_cohort_identity", validate: false, if_not_exists: true
    validate_foreign_key :ab_test_assignments, :ab_test_cohorts, column: %i[ab_test_cohort_id ab_test_id ab_test_variant_id], name: "fk_ab_assignment_cohort_identity"
    reversible do |direction|
      direction.up do
        safety_assured do
          execute <<~SQL
            ALTER TABLE ab_test_cohorts ENABLE ROW LEVEL SECURITY;
            ALTER TABLE ab_test_cohorts FORCE ROW LEVEL SECURITY;
            CREATE POLICY tenant_isolation ON ab_test_cohorts FOR ALL
            USING (paid_tenant_bypass() OR (#{tenant_condition}))
            WITH CHECK (paid_tenant_bypass() OR (#{tenant_condition}));
          SQL
        end
      end
      direction.down { execute "DROP POLICY tenant_isolation ON ab_test_cohorts" }
    end
  end

  private

  def tenant_condition
    <<~SQL.squish
      EXISTS (
        SELECT 1 FROM issues i JOIN projects p ON p.id = i.project_id
        JOIN ab_tests a ON a.id = ab_test_cohorts.ab_test_id
        JOIN prompts t ON t.id = a.prompt_id
        WHERE i.id = ab_test_cohorts.issue_id AND t.project_id = p.id
          AND t.account_id = p.account_id AND p.account_id = paid_current_account_id()
      )
    SQL
  end
end
