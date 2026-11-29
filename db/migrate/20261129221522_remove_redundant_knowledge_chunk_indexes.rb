# frozen_string_literal: true

class RemoveRedundantKnowledgeChunkIndexes < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  # @spec POSTGRESQL-PERSISTENCE-029
  def up
    remove_index :knowledge_chunks, name: "index_knowledge_chunks_on_project_id", algorithm: :concurrently, if_exists: true
    remove_index :knowledge_chunks, name: "index_knowledge_chunks_on_project_id_and_status", algorithm: :concurrently, if_exists: true
  end

  def down
    add_index :knowledge_chunks, :project_id, algorithm: :concurrently, if_not_exists: true
    add_index :knowledge_chunks, [ :project_id, :status ], algorithm: :concurrently, if_not_exists: true
  end
end
