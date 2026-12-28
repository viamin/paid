# frozen_string_literal: true

# @spec POSTGRESQL-PERSISTENCE-OUTCOME-FEEDBACK-PROJECT-INDEX-001
class RemoveRedundantOutcomeFeedbacksProjectIdIndex < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  REDUNDANT_INDEX = "index_outcome_feedbacks_on_project_id"
  COVERING_INDEX = "index_outcome_feedbacks_on_project_id_and_submitted_at"

  def up
    indexes = connection.indexes(:outcome_feedbacks)
    original = indexes.find { |index| index.name == REDUNDANT_INDEX }
    return unless original

    unless redundant_prefix?(original)
      raise ActiveRecord::MigrationError, "Outcome feedback project index no longer matches the valid original prefix"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX }
    unless coverer && coverer.valid? && !coverer.unique && coverer.columns == %w[project_id submitted_at] &&
        plain_btree?(coverer)
      raise ActiveRecord::MigrationError, "Outcome feedback project coverer must be a valid full nonunique btree index"
    end

    remove_index :outcome_feedbacks, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  def down
    existing = connection.indexes(:outcome_feedbacks).find { |index| index.name == REDUNDANT_INDEX }
    if existing
      return if redundant_prefix?(existing)

      raise ActiveRecord::MigrationError, "Outcome feedback project index already exists with an unexpected definition"
    end

    add_index :outcome_feedbacks, :project_id, name: REDUNDANT_INDEX, algorithm: :concurrently
  end

  private

  def redundant_prefix?(index)
    index.valid? && index.columns == [ "project_id" ] && !index.unique && plain_btree?(index)
  end

  def plain_btree?(index)
    index.where.nil? && index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct
  end
end
