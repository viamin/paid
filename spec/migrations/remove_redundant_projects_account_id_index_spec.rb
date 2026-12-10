# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261128094514_remove_redundant_projects_account_id_index")

RSpec.describe RemoveRedundantProjectsAccountIdIndex do # @spec POSTGRESQL-PERSISTENCE-PROJECT-ACCOUNT-INDEX-001
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:prefix) { described_class::UNNEEDED_INDEX_NAME }
  let(:coverer) { described_class::COVERING_INDEX_NAME }
  let(:covering_columns) { %i[account_id active] }

  around do |example|
    with_owned_catalog { example.run }
  end

  it "removes the redundant index and keeps the covering composite usable" do
    original = catalog
    rows = data_rows
    expect(described_class.disable_ddl_transaction).to be(true)

    migration.migrate(:up)

    expect(catalog).to eq(original.except(prefix))
    expect(data_rows).to eq(rows)
  end

  it "rolls back to the legacy single-column index" do
    original = catalog
    rows = data_rows
    migration.migrate(:up)
    migration.migrate(:down)

    expect(catalog).to eq(original)
    expect(data_rows).to eq(rows)

    migration.migrate(:up)
    expect(catalog).to eq(original.except(prefix))
  end

  it "is a no-op when the redundant index is already absent" do
    connection.remove_index :projects, name: prefix
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "refuses to remove the redundant index when the covering composite is missing" do
    connection.remove_index :projects, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(RuntimeError, /#{coverer}/)
    expect(catalog).to eq(original)
  end

  it "refuses to remove the redundant index when the covering composite is a partial index" do
    connection.remove_index :projects, name: coverer
    connection.add_index :projects, covering_columns, name: coverer,
      unique: true, where: "account_id IS NOT NULL"
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(RuntimeError, /#{coverer}/)
    expect(catalog).to eq(original)
  end

  it "rejects a unique coverer without catalog mutation" do
    connection.remove_index :projects, name: coverer
    connection.add_index :projects, covering_columns, name: coverer, unique: true
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(RuntimeError)
    expect(catalog).to eq(original)
  end

  it "rejects different leading coverer columns without catalog mutation" do
    connection.remove_index :projects, name: coverer
    connection.add_index :projects, covering_columns.reverse, name: coverer, unique: true
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(RuntimeError)
    expect(catalog).to eq(original)
  end

  it "rejects an invalid coverer left by a failed concurrent build" do
    connection.remove_index :projects, name: coverer
    connection.execute("INSERT INTO projects (account_id, active) VALUES (1, true)")
    expect do
      connection.add_index :projects, covering_columns,
        name: coverer, unique: true, algorithm: :concurrently
    end.to raise_error(ActiveRecord::RecordNotUnique)
    original = catalog

    expect(original.fetch(coverer).fetch("valid")).to be(false)
    expect { migration.migrate(:up) }.to raise_error(RuntimeError)
    expect(catalog).to eq(original)
  end

  it "keeps an already-restored original prefix on rollback" do
    original = catalog

    expect { migration.migrate(:down) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "does not require a coverer when the prefix is already removed" do
    connection.remove_index :projects, name: prefix
    connection.remove_index :projects, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "preserves an existing outer catalog through fixture cleanup" do
    shared_catalog = catalog("public.projects")
    connection.remove_index :projects, name: coverer
    connection.add_index :projects, covering_columns, name: coverer, unique: true, include: :id
    original = catalog

    with_owned_catalog do
      migration.migrate(:up)
      migration.migrate(:down)
    end

    expect(catalog).to eq(original)
    expect(catalog("public.projects")).to eq(shared_catalog)
  end

  {
    "partial" => { where: "account_id IS NOT NULL" },
    "unique" => { unique: true },
    "hash" => { using: :hash },
    "descending" => { order: :desc },
    "included-column" => { include: :active }
  }.each do |definition, options|
    %i[up down].each do |direction|
      it "rejects a #{definition} prefix during #{direction} without catalog mutation" do
        connection.remove_index :projects, name: prefix
        connection.add_index :projects, :account_id, name: prefix, **options
        original = catalog

        expect { migration.migrate(direction) }.to raise_error(RuntimeError)
        expect(catalog).to eq(original)
      end
    end
  end

  %i[up down].each do |direction|
    it "rejects a different prefix column during #{direction} without catalog mutation" do
      connection.remove_index :projects, name: prefix
      connection.add_index :projects, :active, name: prefix
      original = catalog

      expect { migration.migrate(direction) }.to raise_error(RuntimeError)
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
        expect { migration.migrate(direction) }.to raise_error(RuntimeError)
        expect(catalog).to eq(original)
      end
      expect(data_rows).to eq(rows)
    end

    it "rejects reported prefix opclass drift during #{direction} without catalog mutation" do
      original = catalog
      allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
        method.call(*arguments).each do |index|
          allow(index).to receive(:opclasses).and_return("account_id" => "custom_bigint_ops") if index.name == prefix
        end
      end

      expect { migration.migrate(direction) }.to raise_error(RuntimeError)
      expect(catalog).to eq(original)
    end
  end

  it "rejects a hash coverer without catalog mutation" do
    connection.remove_index :projects, name: coverer
    connection.add_index :projects, :account_id, name: coverer, using: :hash
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(RuntimeError)
    expect(catalog).to eq(original)
  end

  it "rejects a truncated btree coverer without catalog mutation" do
    connection.remove_index :projects, name: coverer
    connection.add_index :projects, :account_id, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(RuntimeError)
    expect(catalog).to eq(original)
  end

  it "reapplies the removal after a rollback" do
    rows = data_rows
    migration.migrate(:up)
    migration.migrate(:down)

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).not_to have_key(prefix)
    expect(catalog).to have_key(coverer)
    expect(data_rows).to eq(rows)
  end

  it "refuses to remove the redundant index when the covering composite is on another relation" do
    connection.remove_index :projects, name: coverer
    connection.create_table(:widgets) { |table| table.bigint :account_id }
    connection.add_index :widgets, :account_id, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(RuntimeError, /#{coverer}/)
    expect(catalog).to eq(original)
  end

  private

  def with_owned_catalog
    schema = "pghero_projects_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      connection.create_table(:projects) do |table|
        table.bigint :account_id
        table.boolean :active
      end
      connection.add_index :projects, :account_id, name: prefix
      connection.add_index :projects, covering_columns, name: coverer
      connection.add_index :projects, :active, name: "retained_definition_lookup"
      connection.execute(<<~SQL)
        INSERT INTO projects (account_id, active)
        VALUES (1, true), (2, false)
      SQL
      yield
    ensure
      connection.schema_search_path = previous_path
      connection.execute("DROP SCHEMA #{schema} CASCADE")
      connection.schema_cache.clear!
    end
  end

  def data_rows
    connection.select_all("SELECT * FROM projects ORDER BY id").to_a
  end

  def catalog(table = "projects")
    connection.select_all(<<~SQL).index_by { |row| row.fetch("name") }
      SELECT c.relname AS name, pg_get_indexdef(c.oid) AS definition, i.indisvalid AS valid, i.indisready AS ready
      FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
      WHERE i.indrelid = #{connection.quote(table)}::regclass
      ORDER BY c.relname
    SQL
  end
end
