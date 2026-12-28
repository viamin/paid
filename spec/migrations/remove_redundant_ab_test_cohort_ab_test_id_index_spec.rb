# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261218222222_remove_redundant_ab_test_cohort_ab_test_id_index")

RSpec.describe RemoveRedundantAbTestCohortAbTestIdIndex do # @spec POSTGRESQL-PERSISTENCE-AB-TEST-COHORT-INDEX-001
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
    expect(plan_for("SELECT * FROM ab_test_cohorts WHERE ab_test_id = 2")).to include(coverer)

    migration.migrate(:down)
    expect(catalog).to eq(original)
    expect(data_rows).to eq(rows)

    migration.migrate(:up)
    expect(catalog).to eq(original.except(redundant))
  end

  it "leaves the catalog unchanged when the redundant index is already absent" do
    connection.remove_index :ab_test_cohorts, name: redundant
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "rejects a missing or invalid covering index without catalog mutation" do
    connection.remove_index :ab_test_cohorts, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)

    connection.add_index :ab_test_cohorts, %i[ab_test_id issue_id], name: coverer, unique: true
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
      { where: "ab_test_id IS NOT NULL" },
      { unique: false },
      { columns: %i[issue_id ab_test_id], unique: true }
    ].each do |options|
      connection.remove_index :ab_test_cohorts, name: coverer
      columns = options.delete(:columns) || %i[ab_test_id issue_id]
      connection.add_index :ab_test_cohorts, columns, name: coverer, **options
      original = catalog

      expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end
  end

  it "rejects a changed redundant index without catalog mutation" do
    connection.remove_index :ab_test_cohorts, name: redundant
    connection.add_index :ab_test_cohorts, :issue_id, name: redundant
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  private

  def with_owned_catalog
    schema = "pghero_ab_test_cohort_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      connection.create_table(:ab_test_cohorts) do |table|
        table.bigint :ab_test_id
        table.bigint :issue_id
      end
      connection.add_index :ab_test_cohorts, :ab_test_id, name: redundant
      connection.add_index :ab_test_cohorts, %i[ab_test_id issue_id], name: coverer, unique: true
      connection.execute(<<~SQL)
        INSERT INTO ab_test_cohorts (ab_test_id, issue_id)
        SELECT 1, g FROM generate_series(1, 20000) AS g
        UNION ALL
        SELECT 2, 20001
      SQL
      connection.execute("ANALYZE ab_test_cohorts")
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
      WHERE i.indrelid = 'ab_test_cohorts'::regclass
      ORDER BY c.relname
    SQL
  end

  def data_rows
    connection.select_all("SELECT * FROM ab_test_cohorts ORDER BY id").to_a
  end

  def plan_for(statement)
    connection.select_values("EXPLAIN (COSTS OFF) #{statement}").join("\n")
  end
end
