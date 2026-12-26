# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127205044_remove_redundant_index_for_pg_hero5541")

RSpec.describe RemoveRedundantIndexForPgHero5541 do # @spec POSTGRESQL-PERSISTENCE-022
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_name) { "index_external_connector_events_on_project_id" }
  let(:covering_name) { "idx_connector_events_project_external_id" }
  let(:covering_columns) { %i[project_id connector_key external_event_id] }

  around do |example|
    schema = "pghero_connector_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      connection.create_table(:external_connector_events) do |table|
        table.bigint :project_id
        table.string :connector_key
        table.string :external_event_id
      end
      connection.add_index :external_connector_events, :project_id, name: removed_name
      connection.add_index :external_connector_events, covering_columns, name: covering_name, unique: true
      connection.execute(<<~SQL)
        INSERT INTO external_connector_events (project_id, connector_key, external_event_id)
        VALUES (1, 'alpha', 'first'), (2, 'beta', 'second')
      SQL
      example.run
    ensure
      connection.schema_search_path = previous_path
      connection.execute("DROP SCHEMA #{schema} CASCADE")
    end
  end

  it "removes only the redundant index and recreates its definition on rollback" do
    original = indexes
    rows = connection.select_all("SELECT * FROM external_connector_events ORDER BY id").to_a

    migration.migrate(:up)
    expect(indexes).to eq(original.except(removed_name))
    expect(connection.select_all("SELECT * FROM external_connector_events ORDER BY id").to_a).to eq(rows)
    migration.migrate(:down)
    expect(indexes).to eq(original)
    migration.migrate(:up)
    expect(indexes).to eq(original.except(removed_name))
  end

  it "retains the original index when its coverer is missing" do
    connection.remove_index :external_connector_events, name: covering_name
    original = indexes

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(indexes).to eq(original)
  end

  it "retains the original index when its coverer is partial" do
    connection.remove_index :external_connector_events, name: covering_name
    connection.add_index :external_connector_events, covering_columns, name: covering_name,
      where: "project_id IS NOT NULL"
    original = indexes

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(indexes).to eq(original)
  end

  it "retains the original index when its coverer has different leading columns" do
    connection.remove_index :external_connector_events, name: covering_name
    connection.add_index :external_connector_events, %i[connector_key project_id external_event_id], name: covering_name
    original = indexes

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(indexes).to eq(original)
  end

  it "retains the original index when its coverer uses a different access method" do
    connection.remove_index :external_connector_events, name: covering_name
    connection.add_index :external_connector_events, :project_id, name: covering_name, using: :hash
    original = indexes

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(indexes).to eq(original)
  end

  it "retains the original index when a failed concurrent build leaves its coverer invalid" do
    connection.remove_index :external_connector_events, name: covering_name
    connection.execute(<<~SQL)
      INSERT INTO external_connector_events (project_id, connector_key, external_event_id)
      VALUES (1, 'alpha', 'first')
    SQL
    expect {
      connection.add_index :external_connector_events, covering_columns, name: covering_name,
        unique: true, algorithm: :concurrently
    }.to raise_error(ActiveRecord::RecordNotUnique)
    original = indexes

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(indexes).to eq(original)
  end

  it "preserves a changed uniqueness contract on the original index" do
    connection.remove_index :external_connector_events, name: removed_name
    connection.add_index :external_connector_events, :project_id, name: removed_name, unique: true
    original = indexes

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(indexes).to eq(original)
  end

  it "refuses rollback over an index recreated with a different definition" do
    migration.migrate(:up)
    connection.add_index :external_connector_events, :project_id, name: removed_name, unique: true
    original = indexes

    expect { migration.migrate(:down) }.to raise_error(ActiveRecord::MigrationError)
    expect(indexes).to eq(original)
  end

  def indexes
    connection.indexes(:external_connector_events).to_h do |index|
      [ index.name, [ index.columns, index.unique, index.where, index.using, index.orders,
        index.opclasses, index.include, index.nulls_not_distinct, index.valid? ] ]
    end
  end
end
