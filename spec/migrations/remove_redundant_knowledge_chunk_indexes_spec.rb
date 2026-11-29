# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261129221522_remove_redundant_knowledge_chunk_indexes")

RSpec.describe RemoveRedundantKnowledgeChunkIndexes do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_names) { %w[index_knowledge_chunks_on_project_id index_knowledge_chunks_on_project_id_and_status] }

  around do |example|
    schema = "pghero_knowledge_chunks_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      prepare_table
      example.run
    ensure
      connection.schema_search_path = previous_path
      connection.execute("DROP SCHEMA #{schema} CASCADE")
    end
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "removes only the redundant prefixes and preserves chunk rows" do
    original_indexes = indexes
    original_rows = rows
    2.times { migration.up }

    expect(indexes).to eq(original_indexes.except(*removed_names))
    expect(rows).to eq(original_rows)
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "restores exact original definitions on repeated rollback without changing rows" do
    original_indexes = indexes
    original_rows = rows
    migration.up
    2.times { migration.down }

    expect(indexes).to eq(original_indexes)
    expect(rows).to eq(original_rows)
  end

  # @spec POSTGRESQL-PERSISTENCE-029
  it "retains project and project/status lookup paths through the compound index" do
    migration.up
    queries = {
      "WHERE project_id = 1" => "idx_knowledge_chunks_project_status_artifact_sequence",
      "WHERE project_id = 1 AND status = 'active'" => "idx_knowledge_chunks_project_status_artifact_sequence"
    }
    queries.each do |query, index|
      plan = connection.transaction do
        connection.execute("SET LOCAL enable_seqscan = off")
        connection.select_value("EXPLAIN (FORMAT JSON) SELECT * FROM knowledge_chunks #{query}")
      end
      expect(plan).to include(index)
    end
    expect(connection.select_values("SELECT status FROM knowledge_chunks WHERE project_id = 1 ORDER BY sequence")).to eq(%w[active stale])
  end

  def indexes
    connection.indexes(:knowledge_chunks).to_h do |index|
      [ index.name, [ index.columns, index.unique, index.where, index.orders, index.valid? ] ]
    end
  end

  def rows
    connection.select_all("SELECT * FROM knowledge_chunks ORDER BY sequence").to_a
  end

  def prepare_table
    connection.create_table(:knowledge_chunks, id: :uuid, default: -> { "gen_random_uuid()" }) do |t|
      t.bigint :knowledge_artifact_id, null: false
      t.bigint :project_id, null: false
      t.string :chunk_type, limit: 50, null: false
      t.text :content, null: false
      t.string :content_hash, limit: 64, null: false
      t.string :status, limit: 50, null: false, default: "active"
      t.integer :sequence, default: 0
      t.timestamps
    end
    connection.add_index :knowledge_chunks, :project_id
    connection.add_index :knowledge_chunks, %i[project_id status]
    connection.add_index :knowledge_chunks, :content_hash
    connection.add_index :knowledge_chunks, :knowledge_artifact_id
    connection.add_index :knowledge_chunks, %i[project_id status knowledge_artifact_id sequence],
      name: "idx_knowledge_chunks_project_status_artifact_sequence"
    connection.execute(<<~SQL)
      INSERT INTO knowledge_chunks (knowledge_artifact_id, project_id, chunk_type, content, content_hash, status, sequence, created_at, updated_at)
      VALUES (1, 1, 'summary', 'first chunk', 'hash-1', 'active', 0, '2026-11-27', '2026-11-27'),
             (1, 1, 'summary', 'second chunk', 'hash-2', 'stale', 1, '2026-11-28', '2026-11-28')
    SQL
  end
end
