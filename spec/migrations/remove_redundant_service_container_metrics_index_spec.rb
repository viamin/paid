# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261128110204_remove_redundant_service_container_metrics_index")

RSpec.describe RemoveRedundantServiceContainerMetricsIndex do # @spec POSTGRESQL-PERSISTENCE-SERVICE-METRICS-INDEX-001
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:prefix) { described_class::REDUNDANT_INDEX }
  let(:coverer) { described_class::COVERING_INDEX }
  let(:covering_columns) { %i[service_container_id recorded_at] }

  around do |example|
    with_owned_catalog { example.run }
  end

  it "removes the redundant index, retains the covering lookup path, and restores it on rollback" do
    original = catalog
    rows = data_rows
    expect(described_class.disable_ddl_transaction).to be(true)

    migration.migrate(:up)

    expect(catalog).to eq(original.except(prefix))
    expect(data_rows).to eq(rows)
    plan = connection.select_values("EXPLAIN (COSTS OFF) SELECT * FROM service_container_metrics WHERE service_container_id = 2").join("\n")
    expect(plan).to include(coverer)

    migration.migrate(:down)
    expect(catalog).to eq(original)
    expect(data_rows).to eq(rows)

    migration.migrate(:up)
    expect(catalog).to eq(original.except(prefix))
    expect(data_rows).to eq(rows)
  end

  it "leaves the catalog unchanged when the prefix and coverer are already absent" do
    connection.remove_index :service_container_metrics, name: prefix
    connection.remove_index :service_container_metrics, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "rejects a missing coverer without catalog mutation" do
    connection.remove_index :service_container_metrics, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  {
    "partial" => { where: "service_container_id IS NOT NULL" },
    "unique" => { unique: true },
    "reversed" => { reverse: true }
  }.each do |definition, options|
    it "rejects a #{definition} coverer without catalog mutation" do
      connection.remove_index :service_container_metrics, name: coverer
      columns = options[:reverse] ? covering_columns.reverse : covering_columns
      connection.add_index :service_container_metrics, columns, name: coverer, **options.except(:reverse)
      original = catalog

      expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end
  end

  it "rejects a reported invalid coverer without catalog mutation" do
    original = catalog
    allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
      method.call(*arguments).each do |index|
        allow(index).to receive(:valid?).and_return(false) if index.name == coverer
      end
    end

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  {
    "partial" => { where: "service_container_id IS NOT NULL" },
    "hash" => { using: :hash },
    "descending" => { order: :desc },
    "included-column" => { include: :recorded_at }
  }.each do |definition, options|
    %i[up down].each do |direction|
      it "rejects a #{definition} prefix during #{direction} without catalog mutation" do
        connection.remove_index :service_container_metrics, name: prefix
        connection.add_index :service_container_metrics, :service_container_id, name: prefix, **options
        original = catalog

        expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
        expect(catalog).to eq(original)
      end
    end
  end

  %i[up down].each do |direction|
    it "rejects different prefix columns during #{direction} without catalog mutation" do
      connection.remove_index :service_container_metrics, name: prefix
      connection.add_index :service_container_metrics, :recorded_at, name: prefix
      original = catalog

      expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end

    it "rejects reported prefix operator-class drift during #{direction}" do
      original = catalog
      allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
        method.call(*arguments).each do |index|
          allow(index).to receive(:opclasses).and_return("service_container_id" => "custom_bigint_ops") if index.name == prefix
        end
      end

      expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end

    it "handles a reported invalid original prefix safely during #{direction}" do
      original = catalog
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
    end
  end

  it "preserves the surrounding and public catalogs through fixture cleanup" do
    original = catalog
    shared = catalog("public.service_container_metrics")

    with_owned_catalog do
      migration.migrate(:up)
      migration.migrate(:down)
    end

    expect(catalog).to eq(original)
    expect(catalog("public.service_container_metrics")).to eq(shared)
  end

  private

  def with_owned_catalog
    schema = "pghero_service_metrics_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      connection.create_table(:service_container_metrics) do |table|
        table.bigint :service_container_id
        table.datetime :recorded_at
        table.integer :memory_bytes
      end
      connection.add_index :service_container_metrics, :service_container_id, name: prefix
      connection.add_index :service_container_metrics, covering_columns, name: coverer
      connection.execute(<<~SQL)
        INSERT INTO service_container_metrics (service_container_id, recorded_at, memory_bytes)
        SELECT 1, now() - (g * interval '1 minute'), 1024 FROM generate_series(1, 5000) AS g
        UNION ALL
        SELECT 2, now() - (g * interval '1 minute'), 2048 FROM generate_series(1, 5) AS g
      SQL
      connection.execute("ANALYZE service_container_metrics")
      yield
    ensure
      connection.schema_search_path = previous_path
      connection.execute("DROP SCHEMA #{schema} CASCADE")
      connection.schema_cache.clear!
    end
  end

  def data_rows
    connection.select_all("SELECT * FROM service_container_metrics ORDER BY id").to_a
  end

  def catalog(table = "service_container_metrics")
    connection.select_all(<<~SQL).index_by { |row| row.fetch("name") }
      SELECT c.relname AS name, pg_get_indexdef(c.oid) AS definition, i.indisvalid AS valid
      FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
      WHERE i.indrelid = #{connection.quote(table)}::regclass
      ORDER BY c.relname
    SQL
  end
end
