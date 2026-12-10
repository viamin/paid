# frozen_string_literal: true

# idx_knowledge_chunks_project_status_artifact_sequence covers both redundant indexes.
# @spec POSTGRESQL-PERSISTENCE-KNOWLEDGE-CHUNK-INDEXES-001
class RemoveRedundantIndexForPgHero5590 < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  COVERING_INDEX_NAME = "idx_knowledge_chunks_project_status_artifact_sequence"
  REDUNDANT_INDEXES = {
    "index_knowledge_chunks_on_project_id" => %w[project_id],
    "index_knowledge_chunks_on_project_id_and_status" => %w[project_id status]
  }.freeze

  def up
    indexes = connection.indexes(:knowledge_chunks)
    redundant_indexes = REDUNDANT_INDEXES.filter_map do |name, columns|
      [ name, columns ] if indexes.any? { |index| index.name == name }
    end
    return if redundant_indexes.empty?

    unless covering_index_valid?(indexes)
      raise ActiveRecord::MigrationError,
        "#{COVERING_INDEX_NAME} is missing or invalid; refusing to drop the covered indexes"
    end

    validate_original_indexes!(indexes)

    REDUNDANT_INDEXES.each_key do |name|
      remove_index :knowledge_chunks, name: name, algorithm: :concurrently, if_exists: true
    end
  end

  def down
    validate_original_indexes!(connection.indexes(:knowledge_chunks), require_valid: true)
    REDUNDANT_INDEXES.each do |name, columns|
      add_index :knowledge_chunks, columns, name: name, algorithm: :concurrently, if_not_exists: true
    end
  end

  private

  def covering_index_valid?(indexes)
    coverer = indexes.find { |index| index.name == COVERING_INDEX_NAME }
    coverer&.valid? && !coverer.unique && coverer.using == :btree && coverer.where.nil? &&
      coverer.columns == %w[project_id status knowledge_artifact_id sequence]
  end

  def validate_original_indexes!(indexes, require_valid: false)
    REDUNDANT_INDEXES.each do |name, columns|
      index = indexes.find { |candidate| candidate.name == name }
      next unless index

      unless (!require_valid || index.valid?) && !index.unique && index.using == :btree &&
          index.where.nil? && index.columns == columns && index.orders.empty? &&
          index.opclasses.empty? && index.include.nil? && !index.nulls_not_distinct
        raise ActiveRecord::MigrationError,
          "#{name} is not the expected original full default-btree prefix; refusing catalog mutation"
      end
    end
  end
end
