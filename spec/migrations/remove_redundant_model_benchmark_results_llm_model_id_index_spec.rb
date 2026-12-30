# frozen_string_literal: true

require "rails_helper"
require Rails.root.join(
  "db/migrate/20261229103000_remove_redundant_model_benchmark_results_llm_model_id_index"
)

RSpec.describe RemoveRedundantModelBenchmarkResultsLlmModelIdIndex do # @spec POSTGRESQL-PERSISTENCE-MODEL-BENCHMARK-INDEX-001
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:redundant) { described_class::REDUNDANT_INDEX }
  let(:coverer) { described_class::COVERING_INDEX }
  let(:identity) { described_class::EVIDENCE_IDENTITY_INDEX }
  let(:identity_columns) do
    "llm_model_id, benchmark_name, evaluated_model, (COALESCE(effort, '')), source, benchmark_version, evaluated_at"
  end

  around do |example|
    with_owned_catalog { example.run }
  end

  it "removes the redundant index and retains the covering and unique evidence indexes" do
    original = catalog
    rows = data_rows
    public_before = public_catalog
    expect(described_class.disable_ddl_transaction).to be(true)

    migration.migrate(:up)

    expect(catalog).to eq(original.except(redundant))
    expect(data_rows).to eq(rows)
    expect(public_catalog).to eq(public_before)
    expect(catalog.fetch(coverer)).to include("valid" => true, "unique" => false)
    expect(catalog.fetch(identity)).to include("valid" => true, "unique" => true)
    expect(plan_for("SELECT * FROM model_benchmark_results WHERE llm_model_id = 2")).to include(coverer)
  end

  it "restores the redundant index on rollback and reapplies cleanly" do
    original = catalog
    rows = data_rows
    public_before = public_catalog

    migration.migrate(:up)
    migration.migrate(:down)

    expect(catalog).to eq(original)
    expect(data_rows).to eq(rows)
    expect(public_catalog).to eq(public_before)

    migration.migrate(:up)

    expect(catalog).to eq(original.except(redundant))
  end

  it "leaves the catalog unchanged when the redundant index is already absent" do
    connection.remove_index :model_benchmark_results, name: redundant
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "rejects a changed redundant index without catalog mutation" do
    connection.remove_index :model_benchmark_results, name: redundant
    connection.add_index :model_benchmark_results, :benchmark_name, name: redundant
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects a missing, partial, unique, differently keyed, or invalid coverer without catalog mutation" do
    variants = [
      nil,
      { where: "llm_model_id IS NOT NULL" },
      { unique: true },
      { columns: %w[evaluated_at llm_model_id] },
      { invalid: true }
    ]

    variants.each do |variant|
      connection.remove_index :model_benchmark_results, name: coverer, if_exists: true
      add_coverer(variant) if variant
      original = catalog

      expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end
  end

  it "rejects a missing, non-unique, or invalid evidence-identity index without catalog mutation" do
    variants = [ nil, { unique: false }, { invalid: true } ]

    variants.each do |variant|
      connection.remove_index :model_benchmark_results, name: identity, if_exists: true
      add_identity(variant) if variant
      original = catalog

      expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end
  end

  it "refuses rollback when a differently defined redundant index already exists" do
    migration.migrate(:up)
    connection.add_index :model_benchmark_results, :benchmark_name, name: redundant
    original = catalog

    expect { migration.migrate(:down) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  private

  def with_owned_catalog
    schema = "pghero_model_benchmark_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      connection.create_table(:model_benchmark_results) do |table|
        table.bigint :llm_model_id, null: false
        table.string :benchmark_name, null: false
        table.string :benchmark_version, null: false
        table.string :source, null: false
        table.string :evaluated_model, null: false
        table.string :effort
        table.datetime :evaluated_at, null: false
      end
      connection.add_index :model_benchmark_results, :llm_model_id, name: redundant
      connection.add_index :model_benchmark_results, %i[llm_model_id evaluated_at], name: coverer
      add_identity({})
      connection.execute(<<~SQL)
        INSERT INTO model_benchmark_results
          (llm_model_id, benchmark_name, benchmark_version, source, evaluated_model, effort, evaluated_at)
        SELECT 1, 'terminal-bench', '4.1', 'artificial_analysis', 'gpt-5.6', 'high',
          TIMESTAMP '2026-01-01 00:00:00' + (g || ' seconds')::interval
        FROM generate_series(1, 20000) AS g
        UNION ALL
        SELECT 2, 'terminal-bench', '4.1', 'artificial_analysis', 'gpt-5.6', 'high',
          TIMESTAMP '2026-06-01 00:00:00'
      SQL
      connection.execute("ANALYZE model_benchmark_results")
      yield
    ensure
      connection.schema_search_path = previous_path
      connection.execute("DROP SCHEMA #{schema} CASCADE")
      connection.schema_cache.clear!
    end
  end

  def add_coverer(options)
    options = options.dup
    invalid = options.delete(:invalid)
    columns = options.delete(:columns) || %w[llm_model_id evaluated_at]
    connection.add_index :model_benchmark_results, columns, name: coverer, **options
    return unless invalid

    stub_invalid(coverer)
  end

  def add_identity(options)
    options = options.dup
    invalid = options.delete(:invalid)
    options[:unique] = true unless options.key?(:unique)
    connection.add_index :model_benchmark_results, identity_columns, name: identity, **options
    return unless invalid

    stub_invalid(identity)
  end

  def stub_invalid(name)
    allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
      method.call(*arguments).each do |index|
        allow(index).to receive(:valid?).and_return(false) if index.name == name
      end
    end
  end

  def catalog
    connection.select_all(<<~SQL).index_by { |row| row.fetch("name") }
      SELECT c.relname AS name, pg_get_indexdef(c.oid) AS definition,
        i.indisvalid AS valid, i.indisunique AS unique
      FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
      WHERE i.indrelid = 'model_benchmark_results'::regclass
      ORDER BY c.relname
    SQL
  end

  def public_catalog
    connection.select_all(<<~SQL).index_by { |row| row.fetch("name") }
      SELECT c.relname AS name, pg_get_indexdef(c.oid) AS definition,
        i.indisvalid AS valid, i.indisunique AS unique
      FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
      JOIN pg_class t ON t.oid = i.indrelid
      WHERE t.relname = 'model_benchmark_results' AND t.relnamespace = 'public'::regnamespace
      ORDER BY c.relname
    SQL
  end

  def data_rows
    connection.select_all("SELECT * FROM model_benchmark_results ORDER BY id").to_a
  end

  def plan_for(statement)
    connection.select_values("EXPLAIN (COSTS OFF) #{statement}").join("\n")
  end
end
