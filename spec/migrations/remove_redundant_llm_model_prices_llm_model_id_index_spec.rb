# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261228190000_remove_redundant_llm_model_prices_llm_model_id_index")

RSpec.describe RemoveRedundantLlmModelPricesLlmModelIdIndex do # @spec POSTGRESQL-PERSISTENCE-022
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
    expect(plan_for("SELECT * FROM llm_model_prices WHERE llm_model_id = 2")).to include(coverer)

    migration.migrate(:down)

    expect(catalog).to eq(original)
    expect(data_rows).to eq(rows)

    migration.migrate(:up)

    expect(catalog).to eq(original.except(redundant))
  end

  it "leaves the catalog unchanged when the redundant index is already absent" do
    connection.remove_index :llm_model_prices, name: redundant
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "rejects a changed redundant index without catalog mutation" do
    connection.remove_index :llm_model_prices, name: redundant
    connection.add_index :llm_model_prices, :route, name: redundant
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "refuses rollback when a differently defined redundant index already exists" do
    migration.migrate(:up)
    connection.add_index :llm_model_prices, :route, name: redundant
    original = catalog

    expect { migration.migrate(:down) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "refuses a missing, invalid, partial, unique, or differently keyed coverer without mutation" do
    variants = [
      nil,
      { where: "llm_model_id IS NOT NULL" },
      { unique: true },
      { columns: %i[route llm_model_id observed_at] },
      { invalid: true }
    ]

    variants.each do |variant|
      connection.remove_index :llm_model_prices, name: coverer, if_exists: true
      add_coverer(variant) if variant
      original = catalog

      expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end
  end

  private

  def with_owned_catalog
    schema = "pghero_llm_model_prices_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    connection.schema_search_path = schema
    connection.create_table(:llm_model_prices) do |table|
      table.bigint :llm_model_id
      table.string :route
      table.string :source
      table.datetime :observed_at
    end
    connection.add_index :llm_model_prices, :llm_model_id, name: redundant
    add_coverer({})
    connection.add_index :llm_model_prices, %i[llm_model_id route source observed_at],
      name: "index_llm_model_prices_evidence_identity", unique: true
    connection.execute(<<~SQL)
      INSERT INTO llm_model_prices (llm_model_id, route, source, observed_at)
      SELECT 1, 'openrouter', 'openrouter_sync', NOW() + (g * INTERVAL '1 second') FROM generate_series(1, 20000) AS g
      UNION ALL SELECT 2, 'openrouter', 'openrouter_sync', NOW()
    SQL
    connection.execute("ANALYZE llm_model_prices")
    yield
  ensure
    connection.schema_search_path = previous_path
    connection.execute("DROP SCHEMA #{schema} CASCADE")
    connection.schema_cache.clear!
  end

  def add_coverer(options)
    options = options.dup
    invalid = options.delete(:invalid)
    columns = options.delete(:columns) || %i[llm_model_id route observed_at]
    connection.add_index :llm_model_prices, columns, name: coverer, **options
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
      WHERE i.indrelid = 'llm_model_prices'::regclass
      ORDER BY c.relname
    SQL
  end

  def data_rows
    connection.select_all("SELECT * FROM llm_model_prices ORDER BY id").to_a
  end

  def plan_for(statement)
    connection.select_values("EXPLAIN (COSTS OFF) #{statement}").join("\n")
  end
end
