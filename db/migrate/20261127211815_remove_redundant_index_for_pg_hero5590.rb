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

    redundant_indexes.each do |name, columns|
      unless redundant_index_valid?(indexes, name, columns)
        raise ActiveRecord::MigrationError,
          "#{name} is not the expected non-unique, non-partial B-tree on " \
          "(#{columns.join(', ')}); refusing to drop it"
      end
    end

    REDUNDANT_INDEXES.each_key do |name|
      remove_index :knowledge_chunks, name: name, algorithm: :concurrently, if_exists: true
    end
  end

  def down
    add_index :knowledge_chunks, [ :project_id ],
      name: "index_knowledge_chunks_on_project_id", algorithm: :concurrently, if_not_exists: true
    add_index :knowledge_chunks, [ :project_id, :status ],
      name: "index_knowledge_chunks_on_project_id_and_status", algorithm: :concurrently, if_not_exists: true
  end

  private

  def covering_index_valid?(indexes)
    coverer = indexes.find { |index| index.name == COVERING_INDEX_NAME }
    coverer&.valid? && coverer.using == :btree && coverer.where.nil? &&
      coverer.columns.first(2) == %w[project_id status]
  end

  def redundant_index_valid?(indexes, name, columns)
    index = indexes.find { |candidate| candidate.name == name }
    index&.valid? && !index.unique && index.using == :btree && index.where.nil? && index.columns == columns
  end
end
