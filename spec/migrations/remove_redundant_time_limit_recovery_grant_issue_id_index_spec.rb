# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261227182029_remove_redundant_time_limit_recovery_grant_issue_id_index")

RSpec.describe RemoveRedundantTimeLimitRecoveryGrantIssueIdIndex do # @spec POSTGRESQL-PERSISTENCE-022
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:redundant) { described_class::REDUNDANT_INDEX }
  let(:coverer) { described_class::COVERING_INDEX }

  around do |example|
    with_owned_catalog { example.run }
  end

  it "removes only the redundant prefix, retains its full coverer, restores it on rollback, and reapplies cleanly" do
    original = catalog
    rows = data_rows

    expect(described_class.disable_ddl_transaction).to be(true)
    expect(catalog.fetch(coverer)).to include("valid" => true, "unique" => false, "partial" => false)

    migration.migrate(:up)

    expect(catalog).to eq(original.except(redundant))
    expect(data_rows).to eq(rows)
    expect(plan_for("SELECT * FROM time_limit_recovery_grants WHERE issue_id = 2")).to include(coverer)

    migration.migrate(:down)

    expect(catalog).to eq(original)
    expect(data_rows).to eq(rows)

    migration.migrate(:up)

    expect(catalog).to eq(original.except(redundant))
  end

  it "leaves the catalog unchanged when the redundant index is already absent" do
    connection.remove_index :time_limit_recovery_grants, name: redundant
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "rejects a changed redundant index without catalog mutation" do
    connection.remove_index :time_limit_recovery_grants, name: redundant
    connection.add_index :time_limit_recovery_grants, :status, name: redundant
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "refuses rollback when a differently defined redundant index already exists" do
    migration.migrate(:up)
    connection.add_index :time_limit_recovery_grants, :status, name: redundant
    original = catalog

    expect { migration.migrate(:down) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "refuses a missing, invalid, partial, unique, or differently keyed coverer without mutation" do
    variants = [
      nil,
      { where: "issue_id IS NOT NULL" },
      { unique: true },
      { columns: %i[status issue_id] },
      { invalid: true }
    ]

    variants.each do |variant|
      connection.remove_index :time_limit_recovery_grants, name: coverer, if_exists: true
      add_coverer(variant) if variant
      original = catalog

      expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end
  end

  private

  def with_owned_catalog
    schema = "pghero_time_limit_recovery_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    connection.schema_search_path = schema
    connection.create_table(:time_limit_recovery_grants) { |table| table.bigint :issue_id; table.string :status }
    connection.add_index :time_limit_recovery_grants, :issue_id, name: redundant
    add_coverer({})
    connection.add_index :time_limit_recovery_grants, :issue_id, name: "index_time_limit_recovery_grants_one_per_issue",
      unique: true, where: "status = 'granted'"
    connection.execute(<<~SQL)
      INSERT INTO time_limit_recovery_grants (issue_id, status)
      SELECT 1, g::text FROM generate_series(1, 20000) AS g
      UNION ALL SELECT 2, 'granted'
    SQL
    connection.execute("ANALYZE time_limit_recovery_grants")
    yield
  ensure
    connection.schema_search_path = previous_path
    connection.execute("DROP SCHEMA #{schema} CASCADE")
    connection.schema_cache.clear!
  end

  def add_coverer(options)
    options = options.dup
    invalid = options.delete(:invalid)
    columns = options.delete(:columns) || %i[issue_id status]
    connection.add_index :time_limit_recovery_grants, columns, name: coverer, **options
    return unless invalid

    allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
      method.call(*arguments).each do |index|
        allow(index).to receive(:valid?).and_return(false) if index.name == coverer
      end
    end
  end

  def catalog
    connection.select_all(<<~SQL).index_by { |row| row.fetch("name") }
      SELECT c.relname AS name, pg_get_indexdef(c.oid) AS definition,
        i.indisvalid AS valid, i.indisunique AS unique, i.indpred IS NOT NULL AS partial
      FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
      WHERE i.indrelid = 'time_limit_recovery_grants'::regclass
      ORDER BY c.relname
    SQL
  end

  def data_rows
    connection.select_all("SELECT * FROM time_limit_recovery_grants ORDER BY id").to_a
  end

  def plan_for(statement)
    connection.select_values("EXPLAIN (COSTS OFF) #{statement}").join("\n")
  end
end
