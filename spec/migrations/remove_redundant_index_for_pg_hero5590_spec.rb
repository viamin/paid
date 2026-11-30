# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127211815_remove_redundant_index_for_pg_hero5590")

RSpec.describe RemoveRedundantIndexForPgHero5590 do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_columns) do
    {
      "index_knowledge_chunks_on_project_id" => %w[project_id],
      "index_knowledge_chunks_on_project_id_and_status" => %w[project_id status]
    }
  end
  let(:covering_name) { described_class::COVERING_INDEX_NAME }
  let(:covering_columns) { %w[project_id status knowledge_artifact_id sequence] }

  def indexes
    connection.indexes(:knowledge_chunks).to_h { |index| [ index.name, index ] }
  end

  def definition(index)
    [ index.columns, index.unique, index.using, index.where, index.orders, index.opclasses, index.comment ]
  end

  def covering_index_valid?
    connection.select_value(<<~SQL.squish)
      SELECT indisvalid FROM pg_index
      WHERE indexrelid = to_regclass(#{connection.quote(covering_name)})
    SQL
  end

  before do
    removed_columns.each do |name, columns|
      connection.add_index :knowledge_chunks, columns, name: name, algorithm: :concurrently unless indexes.key?(name)
    end
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "resolves both covered-index findings and restores both definitions on rollback" do
    original = removed_columns.keys.to_h { |name| [ name, definition(indexes.fetch(name)) ] }
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM knowledge_chunks")
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes.keys & removed_columns.keys).to be_empty
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(covering_index_valid?).to be(true)
    expect(connection.select_value("SELECT COUNT(*) FROM knowledge_chunks")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(original.keys.to_h { |name| [ name, definition(indexes.fetch(name)) ] }).to eq(original)
  ensure
    removed_columns.each do |name, columns|
      connection.add_index :knowledge_chunks, columns, name: name, algorithm: :concurrently unless indexes.key?(name)
    end
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "refuses to drop the covered indexes when the covering index is missing or invalid" do
    connection.remove_index :knowledge_chunks, name: covering_name, algorithm: :concurrently

    expect { ActiveRecord::Migration.suppress_messages { migration.migrate(:up) } }
      .to raise_error(ActiveRecord::MigrationError, /#{covering_name} is missing or invalid/)

    expect(indexes.keys).to include(*removed_columns.keys)
  ensure
    connection.add_index :knowledge_chunks, covering_columns, name: covering_name, algorithm: :concurrently unless indexes.key?(covering_name)
  end
end
