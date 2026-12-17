# frozen_string_literal: true

# idx_on_outcome_feedback_id_occurred_at_22471f19a2 covers the removed index's leading column.
# @spec POSTGRESQL-PERSISTENCE-OUTCOME-FEEDBACK-HISTORY-INDEX-001
class RemoveRedundantOutcomeFeedbackHistoryIndexForPgHero6411 < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  REDUNDANT_INDEX = "index_outcome_feedback_histories_on_outcome_feedback_id"
  COVERING_INDEX = "idx_on_outcome_feedback_id_occurred_at_22471f19a2"

  def up
    indexes = connection.indexes(:outcome_feedback_histories)
    original = indexes.find { |index| index.name == REDUNDANT_INDEX }
    return unless original

    unless original_prefix?(original)
      raise ActiveRecord::MigrationError, "Outcome feedback history index no longer matches the original prefix"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX }
    unless coverer && coverer.valid? && !coverer.unique && coverer.where.nil? &&
        coverer.using == :btree && coverer.columns == %w[outcome_feedback_id occurred_at]
      raise ActiveRecord::MigrationError, "Outcome feedback history coverer must be a valid full nonunique btree index"
    end

    remove_index :outcome_feedback_histories, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  def down
    existing = connection.indexes(:outcome_feedback_histories).find { |index| index.name == REDUNDANT_INDEX }
    if existing
      return if existing.valid? && original_prefix?(existing)

      raise ActiveRecord::MigrationError, "Outcome feedback history index already exists with an unexpected definition"
    end

    add_index :outcome_feedback_histories, :outcome_feedback_id, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  private

  def original_prefix?(index)
    index.columns == [ "outcome_feedback_id" ] && !index.unique && index.where.nil? &&
      index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct
  end
end
