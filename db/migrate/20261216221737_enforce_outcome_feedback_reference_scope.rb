# frozen_string_literal: true

# @spec OUTCOME-FEEDBACK-002 POSTGRESQL-PERSISTENCE-006
class EnforceOutcomeFeedbackReferenceScope < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_scope_index :projects, %i[id account_id], "idx_projects_feedback_scope"
    add_scope_index :users, %i[id account_id], "idx_users_feedback_scope"
    add_scope_index :feature_intents, %i[id project_id], "idx_feature_intents_feedback_scope"
    add_scope_index :outcome_feedbacks, %i[id project_id account_id], "idx_outcome_feedback_parent_scope"

    add_scope_foreign_key :outcome_feedbacks, :projects,
      column: %i[project_id account_id], primary_key: %i[id account_id], name: "fk_outcome_feedback_project_scope"
    add_scope_foreign_key :outcome_feedbacks, :users,
      column: %i[author_id account_id], primary_key: %i[id account_id], name: "fk_outcome_feedback_author_scope"
    add_scope_foreign_key :outcome_feedbacks, :feature_intents,
      column: %i[feature_intent_id project_id], primary_key: %i[id project_id], name: "fk_outcome_feedback_feature_scope"
    add_scope_foreign_key :outcome_feedback_histories, :outcome_feedbacks,
      column: %i[outcome_feedback_id project_id account_id], primary_key: %i[id project_id account_id], name: "fk_outcome_feedback_history_scope"
    add_scope_foreign_key :outcome_feedback_histories, :users,
      column: %i[actor_id account_id], primary_key: %i[id account_id], name: "fk_outcome_feedback_actor_scope"
  end

  def down
    remove_foreign_key :outcome_feedback_histories, name: "fk_outcome_feedback_actor_scope", if_exists: true
    remove_foreign_key :outcome_feedback_histories, name: "fk_outcome_feedback_history_scope", if_exists: true
    remove_foreign_key :outcome_feedbacks, name: "fk_outcome_feedback_feature_scope", if_exists: true
    remove_foreign_key :outcome_feedbacks, name: "fk_outcome_feedback_author_scope", if_exists: true
    remove_foreign_key :outcome_feedbacks, name: "fk_outcome_feedback_project_scope", if_exists: true

    remove_index :outcome_feedbacks, name: "idx_outcome_feedback_parent_scope", algorithm: :concurrently, if_exists: true
    remove_index :feature_intents, name: "idx_feature_intents_feedback_scope", algorithm: :concurrently, if_exists: true
    remove_index :users, name: "idx_users_feedback_scope", algorithm: :concurrently, if_exists: true
    remove_index :projects, name: "idx_projects_feedback_scope", algorithm: :concurrently, if_exists: true
  end

  private

  def add_scope_index(table, columns, name)
    if index_exists?(table, columns, name: name, unique: true, valid: false)
      remove_index table, name: name, algorithm: :concurrently
    end
    return if index_exists?(table, columns, unique: true, valid: true)

    add_index table, columns, name: name, unique: true, algorithm: :concurrently
  end

  # Existing single-column FKs own nulling/cascades. Check their settled result.
  def add_scope_foreign_key(from_table, to_table, **options)
    unless foreign_key_exists?(from_table, to_table, name: options.fetch(:name), column: options.fetch(:column))
      add_foreign_key from_table, to_table, **options, deferrable: :deferred, validate: false
    end
    validate_foreign_key from_table, name: options.fetch(:name)
  end
end
