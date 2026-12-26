# frozen_string_literal: true

class RemoveRedundantIndexForPgHero5549 < ActiveRecord::Migration[8.1] # @spec POSTGRESQL-PERSISTENCE-FEATURE-INTENT-DESIGN-PR-INDEX-001
  disable_ddl_transaction!

  INDEX_NAME = "index_feature_intent_design_prs_on_feature_intent_id"
  COVERING_INDEX_NAME = "index_feature_intent_design_prs_unique_pr"

  def up
    indexes = connection.indexes(:feature_intent_design_prs)
    original = indexes.find { |index| index.name == INDEX_NAME }
    return unless original

    unless original_prefix?(original)
      raise ActiveRecord::MigrationError, "Feature-intent design-PR index no longer matches the original prefix"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX_NAME }
    unless coverer && coverer.valid? && coverer.unique && coverer.where.nil? &&
        coverer.using == :btree && coverer.columns == %w[feature_intent_id pull_request_number]
      raise ActiveRecord::MigrationError, "Feature-intent design-PR coverer must be a valid full unique btree index"
    end

    remove_index :feature_intent_design_prs, name: INDEX_NAME, algorithm: :concurrently
  end

  def down
    existing = connection.indexes(:feature_intent_design_prs).find { |index| index.name == INDEX_NAME }
    if existing
      return if existing.valid? && original_prefix?(existing)

      raise ActiveRecord::MigrationError, "Feature-intent design-PR index already exists with an unexpected definition"
    end

    add_index :feature_intent_design_prs, :feature_intent_id, name: INDEX_NAME, algorithm: :concurrently
  end

  private

  def original_prefix?(index)
    index.columns == [ "feature_intent_id" ] && !index.unique && index.where.nil? &&
      index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct
  end
end
