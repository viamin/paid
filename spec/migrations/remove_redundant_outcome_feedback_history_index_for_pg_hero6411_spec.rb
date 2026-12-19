# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261217105306_remove_redundant_outcome_feedback_history_index_for_pg_hero6411")

RSpec.describe RemoveRedundantOutcomeFeedbackHistoryIndexForPgHero6411 do # @spec POSTGRESQL-PERSISTENCE-OUTCOME-FEEDBACK-HISTORY-INDEX-001
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:redundant) { described_class::REDUNDANT_INDEX }
  let(:coverer) { described_class::COVERING_INDEX }
  let(:covering_columns) { %i[outcome_feedback_id occurred_at] }

  around do |example|
    with_owned_catalog { example.run }
  end

  it "removes the redundant index, retains the covering lookup path, and restores it on rollback" do
    original = catalog
    rows = data_rows
    expect(described_class.disable_ddl_transaction).to be(true)

    migration.migrate(:up)

    expect(catalog).to eq(original.except(redundant))
    expect(data_rows).to eq(rows)
    expect(plan_for("SELECT * FROM outcome_feedback_histories WHERE outcome_feedback_id = 2")).to include(coverer)
    expect(plan_for("SELECT * FROM outcome_feedback_histories WHERE outcome_feedback_id = 2 ORDER BY occurred_at")).to include(coverer)

    migration.migrate(:down)
    expect(catalog).to eq(original)
    expect(data_rows).to eq(rows)

    migration.migrate(:up)
    expect(catalog).to eq(original.except(redundant))
    expect(data_rows).to eq(rows)
  end

  it "leaves the catalog unchanged when the redundant index is already absent" do
    connection.remove_index :outcome_feedback_histories, name: redundant
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "rejects a missing coverer without catalog mutation" do
    connection.remove_index :outcome_feedback_histories, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects a partial coverer without catalog mutation" do
    connection.remove_index :outcome_feedback_histories, name: coverer
    connection.add_index :outcome_feedback_histories, covering_columns, name: coverer,
      where: "outcome_feedback_id IS NOT NULL"
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects a unique coverer without catalog mutation" do
    connection.remove_index :outcome_feedback_histories, name: coverer
    connection.add_index :outcome_feedback_histories, covering_columns, name: coverer, unique: true
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects a differently keyed coverer without catalog mutation" do
    connection.remove_index :outcome_feedback_histories, name: coverer
    connection.add_index :outcome_feedback_histories, covering_columns.reverse, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects an invalid coverer without catalog mutation" do
    original = catalog
    allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
      method.call(*arguments).each do |index|
        allow(index).to receive(:valid?).and_return(false) if index.name == coverer
      end
    end

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  it "rejects an invalid coverer left by a failed concurrent build" do
    connection.remove_index :outcome_feedback_histories, name: coverer
    connection.execute(<<~SQL)
      INSERT INTO outcome_feedback_histories (outcome_feedback_id, occurred_at)
      VALUES (1, '2026-12-17 10:00:00'), (1, '2026-12-17 10:00:00')
    SQL
    expect do
      connection.add_index :outcome_feedback_histories, covering_columns, name: coverer,
        unique: true, algorithm: :concurrently
    end.to raise_error(ActiveRecord::RecordNotUnique)
    original = catalog

    expect(original.fetch(coverer).fetch("valid")).to be(false)
    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
  end

  {
    "partial" => { where: "outcome_feedback_id IS NOT NULL" },
    "hash" => { using: :hash },
    "descending" => { order: :desc },
    "included-column" => { include: :occurred_at }
  }.each do |definition, options|
    %i[up down].each do |direction|
      it "rejects a #{definition} redundant index during #{direction} without catalog mutation" do
        connection.remove_index :outcome_feedback_histories, name: redundant
        connection.add_index :outcome_feedback_histories, :outcome_feedback_id, name: redundant, **options
        original = catalog

        expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
        expect(catalog).to eq(original)
      end
    end
  end

  %i[up down].each do |direction|
    it "rejects a unique redundant index during #{direction} without catalog mutation" do
      # A unique index needs distinct feedback identifiers, so the representative
      # rows are cleared before the conflicting definition is created.
      connection.execute("DELETE FROM outcome_feedback_histories")
      connection.remove_index :outcome_feedback_histories, name: redundant
      connection.add_index :outcome_feedback_histories, :outcome_feedback_id, name: redundant, unique: true
      original = catalog

      expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end
  end

  %i[up down].each do |direction|
    it "rejects different redundant index columns during #{direction} without catalog mutation" do
      connection.remove_index :outcome_feedback_histories, name: redundant
      connection.add_index :outcome_feedback_histories, :project_id, name: redundant
      original = catalog

      expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end

    it "rejects reported redundant index operator-class drift during #{direction}" do
      original = catalog
      allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
        method.call(*arguments).each do |index|
          allow(index).to receive(:opclasses).and_return("outcome_feedback_id" => "custom_bigint_ops") if index.name == redundant
        end
      end

      expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end

    it "handles a reported invalid redundant index safely during #{direction}" do
      original = catalog
      rows = data_rows
      allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
        method.call(*arguments).each do |index|
          allow(index).to receive(:valid?).and_return(false) if index.name == redundant
        end
      end

      if direction == :up
        migration.migrate(direction)
        expect(catalog).to eq(original.except(redundant))
      else
        expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
        expect(catalog).to eq(original)
      end
      expect(data_rows).to eq(rows)
    end
  end

  it "accepts an idempotent rollback when the redundant index already matches the original contract" do
    migration.migrate(:up)
    connection.add_index :outcome_feedback_histories, :outcome_feedback_id, name: redundant, algorithm: :concurrently
    original = catalog

    expect { migration.migrate(:down) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "preserves the surrounding and public catalogs through fixture cleanup" do
    original = catalog
    shared = catalog("public.outcome_feedback_histories")

    with_owned_catalog do
      migration.migrate(:up)
      migration.migrate(:down)
    end

    expect(catalog).to eq(original)
    expect(catalog("public.outcome_feedback_histories")).to eq(shared)
  end

  private

  def with_owned_catalog
    schema = "pghero_outcome_feedback_history_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      connection.create_table(:outcome_feedback_histories) do |table|
        table.bigint :outcome_feedback_id
        table.datetime :occurred_at
        table.bigint :project_id
      end
      connection.add_index :outcome_feedback_histories, :outcome_feedback_id, name: redundant
      connection.add_index :outcome_feedback_histories, covering_columns, name: coverer
      connection.execute(<<~SQL)
        INSERT INTO outcome_feedback_histories (outcome_feedback_id, occurred_at, project_id)
        SELECT 1, now() - (g * interval '1 minute'), 1 FROM generate_series(1, 20000) AS g
        UNION ALL
        SELECT 2, now() - (g * interval '1 minute'), 1 FROM generate_series(1, 5) AS g
      SQL
      connection.execute("ANALYZE outcome_feedback_histories")
      yield
    ensure
      connection.schema_search_path = previous_path
      connection.execute("DROP SCHEMA #{schema} CASCADE")
      connection.schema_cache.clear!
    end
  end

  def data_rows
    connection.select_all("SELECT * FROM outcome_feedback_histories ORDER BY id").to_a
  end

  def catalog(table = "outcome_feedback_histories")
    connection.select_all(<<~SQL).index_by { |row| row.fetch("name") }
      SELECT c.relname AS name, pg_get_indexdef(c.oid) AS definition, i.indisvalid AS valid
      FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
      WHERE i.indrelid = #{connection.quote(table)}::regclass
      ORDER BY c.relname
    SQL
  end

  def plan_for(statement)
    connection.select_values("EXPLAIN (COSTS OFF) #{statement}").join("\n")
  end
end
