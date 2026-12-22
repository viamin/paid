# frozen_string_literal: true

# idx_connector_events_project_external_id covers the removed index's leading columns.
# @spec POSTGRESQL-PERSISTENCE-022
class RemoveRedundantIndexForPgHero5541 < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX_NAME = "index_external_connector_events_on_project_id"
  COVERING_INDEX_NAME = "idx_connector_events_project_external_id"

  def up
    indexes = connection.indexes(:external_connector_events)
    original = indexes.find { |index| index.name == INDEX_NAME }
    return unless original

    unless original_index?(original)
      raise ActiveRecord::MigrationError, "Connector project index no longer matches its original nonunique definition"
    end

    coverer = indexes.find { |index| index.name == COVERING_INDEX_NAME }
    unless coverer&.valid? && coverer.using == :btree && coverer.where.nil? &&
        coverer.columns.first == "project_id" && coverer.opclasses.empty?
      raise ActiveRecord::MigrationError, "Connector coverer must be a valid full btree with a project prefix"
    end

    remove_index :external_connector_events, name: INDEX_NAME, algorithm: :concurrently
  end

  def down
    existing = connection.indexes(:external_connector_events).find { |index| index.name == INDEX_NAME }
    if existing
      return if original_index?(existing)

      raise ActiveRecord::MigrationError, "Connector project index already exists with a different definition"
    end

    add_index :external_connector_events, :project_id, name: INDEX_NAME, algorithm: :concurrently
  end

  private

  def original_index?(index)
    index.valid? && index.columns == [ "project_id" ] && !index.unique && index.where.nil? &&
      index.using == :btree && index.orders.empty? && index.opclasses.empty? &&
      index.include.nil? && !index.nulls_not_distinct && index.comment.nil?
  end
end
