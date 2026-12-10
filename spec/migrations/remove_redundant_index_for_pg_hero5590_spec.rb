# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261127211815_remove_redundant_index_for_pg_hero5590")

RSpec.describe RemoveRedundantIndexForPgHero5590 do # @spec POSTGRESQL-PERSISTENCE-KNOWLEDGE-CHUNK-INDEXES-001
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration) { described_class.new }
  let(:removed_columns) { described_class::REDUNDANT_INDEXES }
  let(:covering_name) { described_class::COVERING_INDEX_NAME }
  let(:covering_columns) { %i[project_id status knowledge_artifact_id sequence] }

  around do |example|
    with_owned_catalog { example.run }
  end

  it "recovers from a partial removal, restores both definitions, and permits reapplication" do
    original = catalog
    rows = data_rows
    expect(described_class.disable_ddl_transaction).to be(true)
    connection.remove_index :knowledge_chunks, name: removed_columns.keys.first

    migration.migrate(:up)
    expect(catalog).to eq(original.except(*removed_columns.keys))
    expect(data_rows).to eq(rows)
    migration.migrate(:down)
    expect(catalog).to eq(original)
    migration.migrate(:up)
    expect(catalog).to eq(original.except(*removed_columns.keys))
  end

  it "refuses to drop the covered indexes when the covering index is missing or invalid" do
    connection.remove_index :knowledge_chunks, name: covering_name
    expect_rejection(:up)
  end

  it "refuses to drop the covered indexes when a same-named index is partial" do
    replace_index(covering_name, covering_columns, where: "status = 'active'")
    expect_rejection(:up)
  end

  it "refuses to drop the covered indexes when a same-named index uses a non-B-tree access method" do
    replace_index(covering_name, :content_tsvector, using: :gin)
    expect_rejection(:up)
  end

  it "refuses to drop the covered indexes when a same-named index has different leading columns" do
    replace_index(covering_name, %i[status project_id knowledge_artifact_id sequence])
    expect_rejection(:up)
  end

  it "refuses to drop a redundant index that has drifted to a unique index" do
    replace_index(removed_columns.keys.first, :project_id, unique: true)
    expect_rejection(:up)
  end

  it "refuses to drop a redundant index that has drifted to different leading columns" do
    replace_index(removed_columns.keys.last, %i[status project_id])
    expect_rejection(:up)
  end

  it "rejects an invalid coverer from an interrupted concurrent build" do
    connection.remove_index :knowledge_chunks, name: covering_name
    connection.execute(<<~SQL)
      INSERT INTO knowledge_chunks (project_id, status, knowledge_artifact_id, sequence)
      VALUES (1, 'active', 11, 1)
    SQL
    expect do
      connection.add_index :knowledge_chunks, covering_columns, name: covering_name,
        unique: true, algorithm: :concurrently
    end.to raise_error(ActiveRecord::RecordNotUnique)
    expect(catalog.fetch(covering_name).fetch("valid")).to be(false)
    expect_rejection(:up)
  end

  it "rejects a unique coverer without changing either prefix" do
    replace_index(covering_name, covering_columns, unique: true)
    expect_rejection(:up)
  end

  it "rejects a truncated same-named coverer" do
    replace_index(covering_name, %i[project_id status])
    expect_rejection(:up)
  end

  it "removes both prefixes while preserving other indexes and complete rows" do
    original = catalog
    rows = data_rows
    migration.migrate(:up)
    expect(catalog).to eq(original.except(*removed_columns.keys))
    expect(data_rows).to eq(rows)
  end

  it "does not require a coverer once both prefixes are absent" do
    (removed_columns.keys + [ covering_name ]).each { |name| connection.remove_index :knowledge_chunks, name: name }
    original = catalog
    expect { migration.migrate(:up) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "keeps exact restored prefixes during repeated rollback" do
    original = catalog
    expect { migration.migrate(:down) }.not_to raise_error
    expect(catalog).to eq(original)
  end

  it "checks every existing rollback target before recreating a missing prefix" do
    connection.remove_index :knowledge_chunks, name: removed_columns.keys.first
    replace_index(removed_columns.keys.last, %i[status project_id])
    expect_rejection(:down)
  end

  it "restores an outer fixture and the public catalog when nested work raises" do
    shared_catalog = catalog("public.knowledge_chunks")
    original = catalog
    expect do
      with_owned_catalog do
        migration.migrate(:up)
        raise "owned fixture interruption"
      end
    end.to raise_error("owned fixture interruption")
    expect(catalog).to eq(original)
    expect(catalog("public.knowledge_chunks")).to eq(shared_catalog)
  end

  removed = {
    "index_knowledge_chunks_on_project_id" => %i[project_id],
    "index_knowledge_chunks_on_project_id_and_status" => %i[project_id status]
  }
  removed.each do |name, columns|
    {
      "partial" => { where: "project_id IS NOT NULL" },
      "unique" => { unique: true },
      "descending" => { order: :desc },
      "included-column" => { include: :knowledge_artifact_id }
    }.each do |definition, options|
      %i[up down].each do |direction|
        it "rejects #{definition} drift for #{name} during #{direction} without mutation" do
          replace_index(name, columns, **options)
          expect_rejection(direction)
        end
      end
    end

    %i[up down].each do |direction|
      it "rejects changed columns for #{name} during #{direction} without mutation" do
        replace_index(name, :knowledge_artifact_id)
        expect_rejection(direction)
      end

      it "handles an invalid original #{name} safely during #{direction}" do
        original = catalog
        allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
          method.call(*arguments).each do |index|
            allow(index).to receive(:valid?).and_return(false) if index.name == name
          end
        end
        if direction == :up
          migration.migrate(direction)
          expect(catalog).to eq(original.except(*removed_columns.keys))
        else
          expect_rejection(direction)
        end
      end

      it "rejects reported opclass drift for #{name} during #{direction}" do
        allow(connection).to receive(:indexes).and_wrap_original do |method, *arguments|
          method.call(*arguments).each do |index|
            allow(index).to receive(:opclasses).and_return("project_id" => "custom_bigint_ops") if index.name == name
          end
        end
        expect_rejection(direction)
      end
    end
  end

  private

  def expect_rejection(direction)
    original = catalog
    rows = data_rows
    expect { migration.migrate(direction) }.to raise_error(ActiveRecord::MigrationError)
    expect(catalog).to eq(original)
    expect(data_rows).to eq(rows)
  end

  def replace_index(name, columns, **options)
    connection.remove_index :knowledge_chunks, name: name
    connection.add_index :knowledge_chunks, columns, name: name, **options
  end

  def with_owned_catalog
    schema = "pghero_knowledge_#{SecureRandom.hex(6)}"
    previous = connection.schema_search_path
    connection.execute("CREATE SCHEMA #{schema}")
    begin
      connection.schema_search_path = schema
      connection.create_table(:knowledge_chunks) do |table|
        table.bigint :project_id
        table.string :status
        table.bigint :knowledge_artifact_id
        table.integer :sequence
        table.tsvector :content_tsvector
      end
      removed_columns.each { |name, columns| connection.add_index :knowledge_chunks, columns, name: name }
      connection.add_index :knowledge_chunks, covering_columns, name: covering_name
      connection.add_index :knowledge_chunks, :knowledge_artifact_id, name: "retained_artifact_lookup"
      connection.execute(<<~SQL)
        INSERT INTO knowledge_chunks (project_id, status, knowledge_artifact_id, sequence)
        VALUES (1, 'active', 11, 1), (2, 'draft', 12, 2)
      SQL
      yield
    ensure
      connection.schema_search_path = previous
      connection.execute("DROP SCHEMA #{schema} CASCADE")
      connection.schema_cache.clear!
    end
  end

  def data_rows
    connection.select_all("SELECT * FROM knowledge_chunks ORDER BY id").to_a
  end

  def catalog(table = "knowledge_chunks")
    connection.select_all(<<~SQL).index_by { |row| row.fetch("name") }
      SELECT c.relname AS name, pg_get_indexdef(c.oid) AS definition, i.indisvalid AS valid
      FROM pg_class c JOIN pg_index i ON i.indexrelid = c.oid
      WHERE i.indrelid = #{connection.quote(table)}::regclass
      ORDER BY c.relname
    SQL
  end
end
