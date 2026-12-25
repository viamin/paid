# frozen_string_literal: true

require "rails_helper"
require Rails.root.join(
  "db/migrate/20261225203957_remove_redundant_pull_request_implementation_links_pull_request_id_index"
)

RSpec.describe RemoveRedundantPullRequestImplementationLinksPullRequestIdIndex do # @spec POSTGRESQL-PERSISTENCE-PR-IMPLEMENTATION-LINK-INDEX-001
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:redundant) { described_class::REDUNDANT_INDEX }
  let(:coverer) { described_class::COVERING_INDEX }

  around do |example|
    with_owned_catalog { example.run }
  end

  it "removes the redundant index, retains the valid unique lookup path, and restores it on rollback" do
    original = catalog
    rows = data_rows
    expect(described_class.disable_ddl_transaction).to be(true)

    migration.migrate(:up)

    expect(catalog).to eq(original.except(redundant))
    expect(data_rows).to eq(rows)
    expect(catalog.fetch(coverer)).to include("valid" => true, "unique" => true)
    expect(plan_for("SELECT * FROM pull_request_implementation_links WHERE pull_request_id = 2")).to include(coverer)

    migration.migrate(:down)
    expect(catalog).to eq(original)
    expect(data_rows).to eq(rows)

    migration.migrate(:up)
    expect(catalog).to eq(original.except(redundant))
  end

  it "leaves the catalog unchanged when the redundant index is already absent" do
    connection.remove_index :pull_request_implementation_links, name: redundant
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "rejects a missing or invalid covering index without catalog mutation" do
    connection.remove_index :pull_request_implementation_links, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)

    connection.add_index :pull_request_implementation_links, %i[pull_request_id issue_id], name: coverer, unique: true
    allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
      method.call(*arguments).each do |index|
        allow(index).to receive(:valid?).and_return(false) if index.name == coverer
      end
    end
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects a partial, nonunique, or differently keyed covering index without catalog mutation" do
    [
      { where: "pull_request_id IS NOT NULL" },
      { unique: false },
      { columns: %i[issue_id pull_request_id], unique: true }
    ].each do |options|
      connection.remove_index :pull_request_implementation_links, name: coverer
      columns = options.delete(:columns) || %i[pull_request_id issue_id]
      connection.add_index :pull_request_implementation_links, columns, name: coverer, **options
      original = catalog

      expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end
  end

  it "rejects a changed redundant index without catalog mutation" do
    connection.remove_index :pull_request_implementation_links, name: redundant
    connection.add_index :pull_request_implementation_links, :issue_id, name: redundant
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  private

  def with_owned_catalog
    schema = "pghero_pr_implementation_link_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      connection.create_table(:pull_request_implementation_links) do |table|
        table.bigint :pull_request_id
        table.bigint :issue_id
        table.string :evidence
      end
      connection.add_index :pull_request_implementation_links, :pull_request_id, name: redundant
      connection.add_index :pull_request_implementation_links, %i[pull_request_id issue_id], name: coverer, unique: true
      connection.execute(<<~SQL)
        INSERT INTO pull_request_implementation_links (pull_request_id, issue_id, evidence)
        SELECT 1, g, 'agent_run' FROM generate_series(1, 20000) AS g
        UNION ALL
        SELECT 2, 20001, 'closing_reference'
      SQL
      connection.execute("ANALYZE pull_request_implementation_links")
      yield
    ensure
      connection.schema_search_path = previous_path
      connection.execute("DROP SCHEMA #{schema} CASCADE")
      connection.schema_cache.clear!
    end
  end

  def catalog
    connection.select_all(<<~SQL).index_by { |row| row.fetch("name") }
      SELECT c.relname AS name, pg_get_indexdef(c.oid) AS definition,
        i.indisvalid AS valid, i.indisunique AS unique
      FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
      WHERE i.indrelid = 'pull_request_implementation_links'::regclass
      ORDER BY c.relname
    SQL
  end

  def data_rows
    connection.select_all("SELECT * FROM pull_request_implementation_links ORDER BY id").to_a
  end

  def plan_for(statement)
    connection.select_values("EXPLAIN (COSTS OFF) #{statement}").join("\n")
  end
end
