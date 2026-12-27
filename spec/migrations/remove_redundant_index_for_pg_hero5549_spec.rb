# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127205405_remove_redundant_index_for_pg_hero5549")

RSpec.describe RemoveRedundantIndexForPgHero5549 do # @spec POSTGRESQL-PERSISTENCE-FEATURE-INTENT-DESIGN-PR-INDEX-001
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:prefix) { "index_feature_intent_design_prs_on_feature_intent_id" }
  let(:coverer) { "index_feature_intent_design_prs_unique_pr" }
  let(:covering_columns) { %i[feature_intent_id pull_request_number] }

  around do |example|
    with_owned_catalog { example.run }
  end

  it "drops the covered feature_intent_id index without blocking writes" do
    original = catalog
    rows = data_rows
    expect(described_class.disable_ddl_transaction).to be(true)

    migration.migrate(:up)

    expect(catalog).to eq(original.except(prefix))
    expect(data_rows).to eq(rows)
  end

  it "removes only the redundant index and recreates its definition on rollback" do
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
    connection.remove_index :feature_intent_design_prs, name: prefix
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "keeps the covered index when the covering index is missing" do
    connection.remove_index :feature_intent_design_prs, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "keeps the covered index when the covering index is partial" do
    connection.remove_index :feature_intent_design_prs, name: coverer
    connection.add_index :feature_intent_design_prs, covering_columns, name: coverer,
      unique: true, where: "feature_intent_id IS NOT NULL"
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects a nonunique coverer without catalog mutation" do
    connection.remove_index :feature_intent_design_prs, name: coverer
    connection.add_index :feature_intent_design_prs, covering_columns, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects different leading coverer columns without catalog mutation" do
    connection.remove_index :feature_intent_design_prs, name: coverer
    connection.add_index :feature_intent_design_prs, covering_columns.reverse, name: coverer, unique: true
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects an invalid coverer left by a failed concurrent build" do
    connection.remove_index :feature_intent_design_prs, name: coverer
    connection.execute("INSERT INTO feature_intent_design_prs (feature_intent_id, pull_request_number) VALUES (1, 11)")
    expect do
      connection.add_index :feature_intent_design_prs, covering_columns,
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
    connection.remove_index :feature_intent_design_prs, name: prefix
    connection.remove_index :feature_intent_design_prs, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "preserves an existing outer catalog through fixture cleanup" do
    shared_catalog = catalog("public.feature_intent_design_prs")
    connection.remove_index :feature_intent_design_prs, name: coverer
    connection.add_index :feature_intent_design_prs, covering_columns, name: coverer, unique: true, include: :id
    original = catalog

    with_owned_catalog do
      migration.migrate(:up)
      migration.migrate(:down)
    end

    expect(catalog).to eq(original)
    expect(catalog("public.feature_intent_design_prs")).to eq(shared_catalog)
  end

  {
    "partial" => { where: "feature_intent_id IS NOT NULL" },
    "unique" => { unique: true },
    "hash" => { using: :hash },
    "descending" => { order: :desc },
    "included-column" => { include: :pull_request_number }
  }.each do |definition, options|
    %i[up down].each do |direction|
      it "rejects a #{definition} prefix during #{direction} without catalog mutation" do
        connection.remove_index :feature_intent_design_prs, name: prefix
        connection.add_index :feature_intent_design_prs, :feature_intent_id, name: prefix, **options
        original = catalog

        expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
        expect(catalog).to eq(original)
      end
    end
  end

  %i[up down].each do |direction|
    it "rejects a different prefix column during #{direction} without catalog mutation" do
      connection.remove_index :feature_intent_design_prs, name: prefix
      connection.add_index :feature_intent_design_prs, :pull_request_number, name: prefix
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
          allow(index).to receive(:opclasses).and_return("feature_intent_id" => "custom_bigint_ops") if index.name == prefix
        end
      end

      expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end
  end

  private

  def with_owned_catalog
    schema = "pghero_design_pr_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      connection.create_table(:feature_intent_design_prs) do |table|
        table.bigint :feature_intent_id
        table.bigint :pull_request_number
      end
      connection.add_index :feature_intent_design_prs, :feature_intent_id, name: prefix
      connection.add_index :feature_intent_design_prs, covering_columns, name: coverer, unique: true
      connection.add_index :feature_intent_design_prs, :pull_request_number, name: "retained_definition_lookup"
      connection.execute(<<~SQL)
        INSERT INTO feature_intent_design_prs (feature_intent_id, pull_request_number)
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
    connection.select_all("SELECT * FROM feature_intent_design_prs ORDER BY id").to_a
  end

  def catalog(table = "feature_intent_design_prs")
    connection.select_all(<<~SQL).index_by { |row| row.fetch("name") }
      SELECT c.relname AS name, pg_get_indexdef(c.oid) AS definition, i.indisvalid AS valid, i.indisready AS ready
      FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
      WHERE i.indrelid = #{connection.quote(table)}::regclass
      ORDER BY c.relname
    SQL
  end
end
