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
  it "recovers from a partial removal, restores both definitions, and permits reapplication" do
    original = removed_columns.keys.to_h { |name| [ name, definition(indexes.fetch(name)) ] }
    covering = definition(indexes.fetch(covering_name))
    count = connection.select_value("SELECT COUNT(*) FROM knowledge_chunks")

    connection.remove_index :knowledge_chunks, name: "index_knowledge_chunks_on_project_id", algorithm: :concurrently
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes.keys & removed_columns.keys).to be_empty
    expect(definition(indexes.fetch(covering_name))).to eq(covering)
    expect(covering_index_valid?).to be(true)
    expect(connection.select_value("SELECT COUNT(*) FROM knowledge_chunks")).to eq(count)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:down) }
    expect(original.keys.to_h { |name| [ name, definition(indexes.fetch(name)) ] }).to eq(original)
    ActiveRecord::Migration.suppress_messages { migration.migrate(:up) }
    expect(indexes.keys & removed_columns.keys).to be_empty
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

  def replace_covering_index!(columns:, using: nil, where: nil)
    connection.remove_index :knowledge_chunks, name: covering_name, algorithm: :concurrently if indexes.key?(covering_name)
    options = { name: covering_name, algorithm: :concurrently }
    options[:using] = using if using
    options[:where] = where if where
    connection.add_index :knowledge_chunks, columns, **options
  end

  def restore_covering_index!
    connection.remove_index :knowledge_chunks, name: covering_name, algorithm: :concurrently if indexes.key?(covering_name)
    connection.add_index :knowledge_chunks, covering_columns, name: covering_name, algorithm: :concurrently
  end

  # A same-named index that merely resembles the covering index must not
  # pass the check: it could leave project_id (and project_id, status)
  # queries without their only applicable index.
  # @spec POSTGRESQL-PERSISTENCE-022
  it "refuses to drop the covered indexes when a same-named index is partial" do
    replace_covering_index!(columns: covering_columns, where: "status = 'active'")

    expect { ActiveRecord::Migration.suppress_messages { migration.migrate(:up) } }
      .to raise_error(ActiveRecord::MigrationError, /#{covering_name} is missing or invalid/)

    expect(indexes.keys).to include(*removed_columns.keys)
  ensure
    restore_covering_index!
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "refuses to drop the covered indexes when a same-named index uses a non-B-tree access method" do
    replace_covering_index!(columns: [ "content_tsvector" ], using: :gin)

    expect { ActiveRecord::Migration.suppress_messages { migration.migrate(:up) } }
      .to raise_error(ActiveRecord::MigrationError, /#{covering_name} is missing or invalid/)

    expect(indexes.keys).to include(*removed_columns.keys)
  ensure
    restore_covering_index!
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "refuses to drop the covered indexes when a same-named index has different leading columns" do
    replace_covering_index!(columns: %w[status project_id knowledge_artifact_id sequence])

    expect { ActiveRecord::Migration.suppress_messages { migration.migrate(:up) } }
      .to raise_error(ActiveRecord::MigrationError, /#{covering_name} is missing or invalid/)

    expect(indexes.keys).to include(*removed_columns.keys)
  ensure
    restore_covering_index!
  end

  def replace_redundant_index!(name:, columns:, unique: false)
    connection.remove_index :knowledge_chunks, name: name, algorithm: :concurrently if indexes.key?(name)
    connection.add_index :knowledge_chunks, columns, name: name, unique: unique, algorithm: :concurrently
  end

  def restore_redundant_index!(name)
    connection.remove_index :knowledge_chunks, name: name, algorithm: :concurrently if indexes.key?(name)
    connection.add_index :knowledge_chunks, removed_columns.fetch(name), name: name, algorithm: :concurrently
  end

  # A same-named redundant index that has drifted to a unique constraint
  # must not be dropped silently: removing it would also remove the
  # uniqueness guarantee callers rely on.
  # @spec POSTGRESQL-PERSISTENCE-022
  it "refuses to drop a redundant index that has drifted to a unique index" do
    replace_redundant_index!(name: "index_knowledge_chunks_on_project_id", columns: %w[project_id], unique: true)

    expect { ActiveRecord::Migration.suppress_messages { migration.migrate(:up) } }
      .to raise_error(ActiveRecord::MigrationError, /index_knowledge_chunks_on_project_id is not the expected/)

    expect(indexes.keys).to include(*removed_columns.keys)
  ensure
    restore_redundant_index!("index_knowledge_chunks_on_project_id")
  end

  # @spec POSTGRESQL-PERSISTENCE-022
  it "refuses to drop a redundant index that has drifted to different leading columns" do
    replace_redundant_index!(name: "index_knowledge_chunks_on_project_id_and_status", columns: %w[status project_id])

    expect { ActiveRecord::Migration.suppress_messages { migration.migrate(:up) } }
      .to raise_error(ActiveRecord::MigrationError, /index_knowledge_chunks_on_project_id_and_status is not the expected/)

    expect(indexes.keys).to include(*removed_columns.keys)
  ensure
    restore_redundant_index!("index_knowledge_chunks_on_project_id_and_status")
  end
end
