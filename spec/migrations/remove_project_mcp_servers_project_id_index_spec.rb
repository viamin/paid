# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261128081910_remove_project_mcp_servers_project_id_index")

RSpec.describe RemoveProjectMcpServersProjectIdIndex do # @spec POSTGRESQL-PERSISTENCE-PROJECT-MCP-SERVER-INDEX-001
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:prefix) { described_class::INDEX_NAME }
  let(:coverer) { described_class::COVERING_INDEX_NAME }
  let(:covering_columns) { %i[project_id mcp_server_definition_id] }

  around do |example|
    with_owned_catalog { example.run }
  end

  it "drops the covered project_id index without blocking writes" do
    original = catalog
    rows = data_rows
    expect(described_class.disable_ddl_transaction).to be(true)

    migration.migrate(:up)

    expect(catalog).to eq(original.except(prefix))
    expect(data_rows).to eq(rows)
  end

  it "re-creates the covered project_id index on rollback" do
    original = catalog
    rows = data_rows
    migration.migrate(:up)
    migration.migrate(:down)

    expect(catalog).to eq(original)
    expect(data_rows).to eq(rows)

    migration.migrate(:up)
    expect(catalog).to eq(original.except(prefix))
  end

  it "leaves the catalog untouched when the covered index is already absent" do
    connection.remove_index :project_mcp_servers, name: prefix
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "keeps the covered index when the covering index is missing" do
    connection.remove_index :project_mcp_servers, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "keeps the covered index when the covering index is partial" do
    connection.remove_index :project_mcp_servers, name: coverer
    connection.add_index :project_mcp_servers, covering_columns, name: coverer,
      unique: true, where: "project_id IS NOT NULL"
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects a nonunique coverer without catalog mutation" do
    connection.remove_index :project_mcp_servers, name: coverer
    connection.add_index :project_mcp_servers, covering_columns, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects different leading coverer columns without catalog mutation" do
    connection.remove_index :project_mcp_servers, name: coverer
    connection.add_index :project_mcp_servers, covering_columns.reverse, name: coverer, unique: true
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects an invalid coverer left by a failed concurrent build" do
    connection.remove_index :project_mcp_servers, name: coverer
    connection.execute("INSERT INTO project_mcp_servers (project_id, mcp_server_definition_id) VALUES (1, 11)")
    expect do
      connection.add_index :project_mcp_servers, covering_columns,
        name: coverer, unique: true, algorithm: :concurrently
    end.to raise_error(ActiveRecord::RecordNotUnique)
    original = catalog

    expect(original.fetch(coverer).fetch("valid")).to be(false)
    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "keeps an already-restored original prefix on rollback" do
    original = catalog

    expect { migration.migrate(:down) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "does not require a coverer when the prefix is already removed" do
    connection.remove_index :project_mcp_servers, name: prefix
    connection.remove_index :project_mcp_servers, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "preserves an existing outer catalog through fixture cleanup" do
    shared_catalog = catalog("public.project_mcp_servers")
    connection.remove_index :project_mcp_servers, name: coverer
    connection.add_index :project_mcp_servers, covering_columns, name: coverer, unique: true, include: :id
    original = catalog

    with_owned_catalog do
      migration.migrate(:up)
      migration.migrate(:down)
    end

    expect(catalog).to eq(original)
    expect(catalog("public.project_mcp_servers")).to eq(shared_catalog)
  end

  {
    "partial" => { where: "project_id IS NOT NULL" },
    "unique" => { unique: true },
    "hash" => { using: :hash },
    "descending" => { order: :desc },
    "included-column" => { include: :mcp_server_definition_id }
  }.each do |definition, options|
    %i[up down].each do |direction|
      it "rejects a #{definition} prefix during #{direction} without catalog mutation" do
        connection.remove_index :project_mcp_servers, name: prefix
        connection.add_index :project_mcp_servers, :project_id, name: prefix, **options
        original = catalog

        expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
        expect(catalog).to eq(original)
      end
    end
  end

  %i[up down].each do |direction|
    it "rejects a different prefix column during #{direction} without catalog mutation" do
      connection.remove_index :project_mcp_servers, name: prefix
      connection.add_index :project_mcp_servers, :mcp_server_definition_id, name: prefix
      original = catalog

      expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end

    it "handles a reported invalid original prefix safely during #{direction}" do
      original = catalog
      rows = data_rows
      allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
        method.call(*arguments).each do |index|
          allow(index).to receive(:valid?).and_return(false) if index.name == prefix
        end
      end

      if direction == :up
        migration.migrate(direction)
        expect(catalog).to eq(original.except(prefix))
      else
        expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
        expect(catalog).to eq(original)
      end
      expect(data_rows).to eq(rows)
    end

    it "rejects reported prefix opclass drift during #{direction} without catalog mutation" do
      original = catalog
      allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
        method.call(*arguments).each do |index|
          allow(index).to receive(:opclasses).and_return("project_id" => "custom_bigint_ops") if index.name == prefix
        end
      end

      expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end
  end

  private

  def with_owned_catalog
    schema = "pghero_project_mcp_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      connection.create_table(:project_mcp_servers) do |table|
        table.bigint :project_id
        table.bigint :mcp_server_definition_id
      end
      connection.add_index :project_mcp_servers, :project_id, name: prefix
      connection.add_index :project_mcp_servers, covering_columns, name: coverer, unique: true
      connection.add_index :project_mcp_servers, :mcp_server_definition_id, name: "retained_definition_lookup"
      connection.execute(<<~SQL)
        INSERT INTO project_mcp_servers (project_id, mcp_server_definition_id)
        VALUES (1, 11), (2, 12)
      SQL
      yield
    ensure
      connection.schema_search_path = previous_path
      connection.execute("DROP SCHEMA #{schema} CASCADE")
      connection.schema_cache.clear!
    end
  end

  def data_rows
    connection.select_all("SELECT * FROM project_mcp_servers ORDER BY id").to_a
  end

  def catalog(table = "project_mcp_servers")
    connection.select_all(<<~SQL).index_by { |row| row.fetch("name") }
      SELECT c.relname AS name, pg_get_indexdef(c.oid) AS definition, i.indisvalid AS valid
      FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
      WHERE i.indrelid = #{connection.quote(table)}::regclass
      ORDER BY c.relname
    SQL
  end
end
