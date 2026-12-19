# frozen_string_literal: true

# @spec OUTCOME-FEEDBACK-002 POSTGRESQL-PERSISTENCE-006
class AllowOutcomeFeedbackParentTeardown < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    create_function :prevent_outcome_feedback_history_mutation, version: 2
    replace_feedback_foreign_key(:cascade)
  end

  def down
    replace_feedback_foreign_key(:restrict)
    create_function :prevent_outcome_feedback_history_mutation, version: 1
  end

  private

  # Install and validate the replacement before removing the old constraint.
  # This also permits resuming after an interrupted nontransactional migration.
  def replace_feedback_foreign_key(action)
    previous = connection.foreign_keys(:outcome_feedback_histories).select do |key|
      key.to_table == "outcome_feedbacks" && key.column == "outcome_feedback_id"
    end
    replacement = previous.find { |key| key.on_delete == action }
    unless replacement
      options = { column: :outcome_feedback_id, on_delete: action, validate: false }
      options[:name] = "fk_outcome_feedback_history_cascade" if action == :cascade
      add_foreign_key :outcome_feedback_histories, :outcome_feedbacks, **options
      replacement = connection.foreign_keys(:outcome_feedback_histories).find do |key|
        key.to_table == "outcome_feedbacks" && key.column == "outcome_feedback_id" && key.on_delete == action
      end
    end
    validate_foreign_key :outcome_feedback_histories, name: replacement.name
    previous.reject { |key| key.name == replacement.name }.each do |key|
      remove_foreign_key :outcome_feedback_histories, name: key.name
    end
  end
end
