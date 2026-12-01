# frozen_string_literal: true

require "rails_helper"
require Rails.root.glob("db/migrate/*_remove_redundant_review_dependency_build_project_index.rb").sole

RSpec.describe RemoveRedundantReviewDependencyBuildProjectIndex do # @spec POSTGRESQL-PERSISTENCE-030
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:legacy) { "index_review_dependency_builds_on_project_id" }
  let(:coverer) { "idx_review_dependency_build_identity" }

  around do |example|
    schema = "pghero_review_dependency_builds_#{SecureRandom.hex(6)}"
    previous_path = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      prepare_table
      example.run
    ensure
      connection.schema_search_path = previous_path
      connection.execute("DROP SCHEMA #{schema} CASCADE")
    end
  end

  it "removes only the redundant index while retaining the valid identity index and rows" do
    original = indexes
    rows = connection.select_all("SELECT * FROM review_dependency_builds").to_a

    migration.migrate(:up)

    expect(indexes).to eq(original.except(legacy))
    expect(indexes.fetch(coverer)).to eq([ %w[project_id dependency_key], true, :btree, nil, true ])
    expect(connection.select_all("SELECT * FROM review_dependency_builds").to_a).to eq(rows)
  end

  it "restores the exact original catalog on rollback and permits reapplication" do
    original = indexes

    migration.migrate(:up)
    migration.migrate(:down)

    expect(indexes).to eq(original)
    migration.migrate(:up)
    expect(indexes).not_to have_key(legacy)
  end

  it "uses the retained identity index for project lookups after removal" do
    migration.migrate(:up)

    plan = connection.transaction do
      connection.execute("SET LOCAL enable_seqscan = off")
      connection.select_value("EXPLAIN (FORMAT JSON) SELECT * FROM review_dependency_builds WHERE project_id = 1")
    end

    expect(plan).to include(coverer)
  end

  it "retains project dependency identity uniqueness after removal" do
    migration.migrate(:up)

    expect do
      connection.execute("INSERT INTO review_dependency_builds (project_id, dependency_key, status) VALUES (1, 'base', 'complete')")
    end.to raise_error(ActiveRecord::RecordNotUnique)
    expect do
      connection.execute("INSERT INTO review_dependency_builds (project_id, dependency_key, status) VALUES (2, 'base', 'complete')")
    end.not_to raise_error
  end

  it "refuses removal when the redundant index has included columns" do
    connection.remove_index :review_dependency_builds, name: legacy
    connection.add_index :review_dependency_builds, :project_id, name: legacy, include: :status

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError, /project index/)
    expect(connection.indexes(:review_dependency_builds).find { |index| index.name == legacy }.include).to eq([ "status" ])
  end

  it "refuses removal when the retained index is invalid" do
    connection.remove_index :review_dependency_builds, name: coverer, unique: true
    connection.execute("INSERT INTO review_dependency_builds (project_id, dependency_key, status) VALUES (1, 'base', 'queued')")
    expect do
      connection.add_index :review_dependency_builds, %i[project_id dependency_key], name: coverer,
        unique: true, algorithm: :concurrently
    end.to raise_error(ActiveRecord::RecordNotUnique)
    original = indexes

    expect { migration.migrate(:up) }.to raise_error(ActiveRecord::MigrationError, /identity coverer/)
    expect(indexes).to eq(original)
  end

  def indexes
    connection.indexes(:review_dependency_builds).to_h do |index|
      [ index.name, [ index.columns, index.unique, index.using, index.where, index.valid? ] ]
    end
  end

  def prepare_table
    connection.create_table(:review_dependency_builds) do |table|
      table.bigint :project_id
      table.string :dependency_key
      table.string :status
    end
    connection.add_index :review_dependency_builds, :project_id, name: legacy
    connection.add_index :review_dependency_builds, %i[project_id dependency_key], name: coverer, unique: true
    connection.add_index :review_dependency_builds, :status, name: "retained_status_lookup"
    connection.execute("INSERT INTO review_dependency_builds (project_id, dependency_key, status) VALUES (1, 'base', 'queued')")
  end
end
