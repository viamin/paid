# frozen_string_literal: true

require "rails_helper"
require Rails.root.glob("db/migrate/*_remove_redundant_outcome_feedbacks_project_id_index.rb").sole

RSpec.describe RemoveRedundantOutcomeFeedbacksProjectIdIndex do # @spec POSTGRESQL-PERSISTENCE-OUTCOME-FEEDBACK-PROJECT-INDEX-001
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:redundant) { described_class::REDUNDANT_INDEX }
  let(:coverer) { described_class::COVERING_INDEX }
  let(:redundant_pattern) { /\b#{Regexp.escape(redundant)}\b/ }

  around do |example|
    with_owned_catalog { example.run }
  end

  it "removes the redundant project index, retains the composite coverer, and preserves rows" do
    original = catalog
    rows = row_summary

    migration.migrate(:up)

    expect(catalog).to eq(original.except(redundant))
    expect(catalog.fetch(coverer).fetch("definition")).to include("USING btree (project_id, submitted_at)")
    expect(row_summary).to eq(rows)
  end

  it "serves representative project lookups and project-scoped submission ordering from the retained composite index" do
    migration.migrate(:up)

    lookup = explain("SELECT * FROM outcome_feedbacks WHERE project_id = 42")
    ordered = explain_ordered("SELECT * FROM outcome_feedbacks WHERE project_id = 42 ORDER BY submitted_at")

    expect(lookup).to include(coverer)
    expect(lookup).not_to match(redundant_pattern)
    expect(ordered).to include(coverer)
    expect(ordered).not_to match(/\bSort\b/)
  end

  it "restores the original index definition on rollback and permits reapplication" do
    original = catalog

    migration.migrate(:up)
    migration.migrate(:down)

    expect(catalog).to eq(original)

    migration.migrate(:up)

    expect(catalog).to eq(original.except(redundant))
  end

  it "leaves the catalog unchanged when the redundant index is already absent" do
    connection.remove_index :outcome_feedbacks, name: redundant
    original = catalog

    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "rejects a missing coverer without catalog mutation" do
    connection.remove_index :outcome_feedbacks, name: coverer
    original = catalog

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError, /coverer/)
    expect(catalog).to eq(original)
  end

  {
    "partial" => { where: "project_id IS NOT NULL" },
    "unique" => { unique: true },
    "reversed" => { order: { project_id: :desc } }
  }.each do |definition, options|
    it "rejects a #{definition} coverer without catalog mutation" do
      connection.remove_index :outcome_feedbacks, name: coverer
      connection.add_index :outcome_feedbacks, %i[project_id submitted_at], name: coverer, **options
      original = catalog

      expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError, /coverer/)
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

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError, /coverer/)
    expect(catalog).to eq(original)
  end

  {
    "partial" => { where: "project_id IS NOT NULL" },
    "unique" => { unique: true },
    "descending" => { order: { project_id: :desc } },
    "included-column" => { include: :submitted_at }
  }.each do |definition, options|
    %i[up down].each do |direction|
      it "rejects a #{definition} redundant index during #{direction} without catalog mutation" do
        collapse_projects_to_one_row if options[:unique]
        connection.remove_index :outcome_feedbacks, name: redundant
        connection.add_index :outcome_feedbacks, :project_id, name: redundant, **options
        original = catalog

        expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
        expect(catalog).to eq(original)
      end
    end
  end

  %i[up down].each do |direction|
    it "rejects a redundant index on another column during #{direction} without catalog mutation" do
      connection.remove_index :outcome_feedbacks, name: redundant
      connection.add_index :outcome_feedbacks, :account_id, name: redundant
      original = catalog

      expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end
  end

  %i[up down].each do |direction|
    it "rejects a reported invalid redundant index during #{direction} without catalog mutation" do
      original = catalog
      allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
        method.call(*arguments).each do |index|
          allow(index).to receive(:valid?).and_return(false) if index.name == redundant
        end
      end

      expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
      expect(catalog).to eq(original)
    end
  end

  it "preserves the public outcome feedback catalog through fixture cleanup" do
    shared = catalog("public.outcome_feedbacks")

    with_owned_catalog do
      migration.migrate(:up)
      migration.migrate(:down)
    end

    expect(catalog("public.outcome_feedbacks")).to eq(shared)
  end

  private

  def with_owned_catalog
    schema = "pghero_outcome_feedbacks_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      connection.create_table(:outcome_feedbacks) do |table|
        table.bigint :account_id, null: false
        table.bigint :author_id, null: false
        table.bigint :project_id, null: false
        table.datetime :submitted_at, null: false
        table.string :state, null: false, default: "active"
      end
      connection.add_index :outcome_feedbacks, :project_id, name: redundant
      connection.add_index :outcome_feedbacks, %i[project_id submitted_at], name: coverer
      connection.execute(<<~SQL)
        INSERT INTO outcome_feedbacks (account_id, author_id, project_id, submitted_at)
        SELECT 1, 1, project, now() - (row_number * interval '1 minute')
        FROM generate_series(1, 200) AS project, generate_series(1, 50) AS row_number
        WHERE project <> 42
        UNION ALL
        SELECT 1, 1, 42, now() - (row_number * interval '1 minute') FROM generate_series(1, 4) AS row_number
      SQL
      connection.execute("ANALYZE outcome_feedbacks")
      yield
    ensure
      connection.schema_search_path = previous_path
      connection.execute("DROP SCHEMA #{schema} CASCADE")
      connection.schema_cache.clear!
    end
  end

  def catalog(table = "outcome_feedbacks")
    connection.select_all(<<~SQL).index_by { |row| row.fetch("name") }
      SELECT c.relname AS name, pg_get_indexdef(c.oid) AS definition, i.indisvalid AS valid
      FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
      WHERE i.indrelid = #{connection.quote(table)}::regclass
      ORDER BY c.relname
    SQL
  end

  def row_summary
    connection.select_all(<<~SQL).to_a
      SELECT count(*)::bigint AS rows, sum(id) AS id_sum, sum(project_id) AS project_sum,
             min(submitted_at) AS first_submitted_at, max(submitted_at) AS last_submitted_at
      FROM outcome_feedbacks
    SQL
  end

  # Keeps one feedback row per project so a unique project index can be built.
  def collapse_projects_to_one_row
    connection.execute(<<~SQL)
      DELETE FROM outcome_feedbacks
      WHERE id NOT IN (SELECT min(id) FROM outcome_feedbacks GROUP BY project_id)
    SQL
  end

  def explain(sql)
    connection.select_values("EXPLAIN (COSTS OFF) #{sql}").join("\n")
  end

  # A bitmap scan cannot preserve index order, so disabling it proves that the
  # retained composite index itself satisfies the submitted_at ordering.
  def explain_ordered(sql)
    connection.transaction do
      connection.execute("SET LOCAL enable_bitmapscan = off")
      explain(sql)
    end
  end
end
