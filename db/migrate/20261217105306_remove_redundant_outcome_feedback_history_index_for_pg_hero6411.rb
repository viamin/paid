# frozen_string_literal: true

# idx_on_outcome_feedback_id_occurred_at_22471f19a2 covers the removed index's leading column.
# @spec POSTGRESQL-PERSISTENCE-022
class RemoveRedundantOutcomeFeedbackHistoryIndexForPgHero6411 < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    remove_index :outcome_feedback_histories,
      name: "index_outcome_feedback_histories_on_outcome_feedback_id", algorithm: :concurrently
  end

  def down
    add_index :outcome_feedback_histories, :outcome_feedback_id,
      name: "index_outcome_feedback_histories_on_outcome_feedback_id", algorithm: :concurrently
  end
end
