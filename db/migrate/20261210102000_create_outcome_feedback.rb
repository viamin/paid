# frozen_string_literal: true

# @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-002 OUTCOME-FEEDBACK-004 OUTCOME-FEEDBACK-005 OUTCOME-FEEDBACK-009 OUTCOME-FEEDBACK-011
class CreateOutcomeFeedback < ActiveRecord::Migration[8.1]
  def up
    create_table :outcome_feedbacks,
      comment: "Revision-bound human feedback. It is distinct from recorder-owned quality metrics." do |t|
      t.references :account, null: false, foreign_key: { on_delete: :cascade }
      t.references :project, null: false, foreign_key: { on_delete: :cascade }
      t.references :author, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :feature_intent, foreign_key: { on_delete: :nullify }
      t.uuid :public_id, null: false, default: -> { "gen_random_uuid()" }
      t.string :target_kind, null: false, limit: 20
      t.string :target_key, null: false
      t.string :criterion_key
      t.string :criterion_revision
      t.string :implementation_revision
      t.string :acceptance_revision
      t.string :vote, null: false, limit: 12
      t.string :state, null: false, default: "active", limit: 12
      t.integer :generation, null: false, default: 1
      t.text :expected_behavior
      t.text :observed_behavior
      t.datetime :submitted_at, null: false
      t.datetime :withdrawn_at
      t.timestamps
    end

    create_table :outcome_feedback_histories,
      comment: "Append-only history of outcome-feedback submissions, changes, and withdrawals." do |t|
      t.references :account, null: false, foreign_key: { on_delete: :cascade }
      t.references :project, null: false, foreign_key: { on_delete: :cascade }
      t.references :outcome_feedback, null: false, foreign_key: { on_delete: :restrict }
      t.references :actor, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :event, null: false, limit: 20
      t.string :vote
      t.text :expected_behavior
      t.text :observed_behavior
      t.string :implementation_revision
      t.string :acceptance_revision
      t.datetime :occurred_at, null: false
      t.timestamps
    end

    add_index :outcome_feedbacks, :public_id, unique: true
    add_index :outcome_feedbacks, %i[project_id author_id target_kind target_key],
      unique: true, where: "state = 'active'", name: "index_outcome_feedback_active_author_target"
    add_index :outcome_feedbacks, %i[project_id submitted_at]
    add_index :outcome_feedback_histories, %i[outcome_feedback_id occurred_at]

    add_check_constraint :outcome_feedbacks, "target_kind IN ('project', 'feature', 'criterion')", name: "outcome_feedback_target_kind"
    add_check_constraint :outcome_feedbacks, "vote IN ('positive', 'negative')", name: "outcome_feedback_vote"
    add_check_constraint :outcome_feedbacks, "state IN ('active', 'withdrawn')", name: "outcome_feedback_state"
    add_check_constraint :outcome_feedbacks, "generation > 0", name: "outcome_feedback_generation"
    add_check_constraint :outcome_feedback_histories, "event IN ('submitted', 'withdrawn')", name: "outcome_feedback_history_event"

    enable_rls(:outcome_feedbacks)
    enable_rls(:outcome_feedback_histories)
    prevent_history_mutation
  end

  def down
    drop_table :outcome_feedback_histories
    drop_table :outcome_feedbacks
    drop_function :prevent_outcome_feedback_history_mutation
  end

  private

  def enable_rls(table)
    safety_assured do
      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
      execute <<~SQL
        CREATE POLICY tenant_isolation ON #{table}
        AS PERMISSIVE FOR ALL
        USING (paid_tenant_bypass() OR #{table}.account_id = paid_current_account_id())
        WITH CHECK (paid_tenant_bypass() OR #{table}.account_id = paid_current_account_id())
      SQL
    end
  end

  def prevent_history_mutation
    safety_assured do
      execute <<~SQL
        CREATE FUNCTION prevent_outcome_feedback_history_mutation()
        RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
          RAISE EXCEPTION 'outcome feedback history is append-only';
        END;
        $$;
        CREATE TRIGGER outcome_feedback_histories_immutable
        BEFORE UPDATE OR DELETE ON outcome_feedback_histories
        FOR EACH ROW EXECUTE FUNCTION prevent_outcome_feedback_history_mutation();
      SQL
    end
  end
end
