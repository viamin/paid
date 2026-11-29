# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261129052631_remove_redundant_facet_confidence_evaluation_label_index")

# PgHero flagged idx_on_facet_confidence_evaluation_id_2126f02a77 -- the
# Rails-derived single-column index on
# facet_confidence_evaluation_labels.facet_confidence_evaluation_id -- as a
# duplicate of the unique composite idx_facet_confidence_evaluation_labels_case,
# whose leading column already serves every evaluation-scoped lookup. The
# repair drops only the redundant index, concurrently and reversibly; the
# covering index, the recorded-by index, both foreign keys, row-level
# security, and application rows are untouched. CI loads the test database
# from the canonical schema, where the redundant index is absent after the
# repair, so every example stages the legacy index before exercising the
# migration and removes it again afterwards, leaving no catalog residue.
# @spec POSTGRESQL-PERSISTENCE-014
RSpec.describe RemoveRedundantFacetConfidenceEvaluationLabelIndex do
  self.use_transactional_tests = false

  let(:migration) { described_class.new }
  let(:connection) { ActiveRecord::Base.connection }
  let(:issue) { create(:issue) }
  let(:redundant_index_name) { described_class::REDUNDANT_INDEX_NAME }
  let(:covering_index_name) { described_class::COVERING_INDEX_NAME }

  include MigrationSpecHelpers

  around do |example|
    TenantContext.with_system_access { clear_evaluation_test_data }
    stage_redundant_index
    example.run
  ensure
    TenantContext.with_system_access { clear_evaluation_test_data }
    drop_redundant_index
    refresh_label_catalog
  end

  it "removes only the redundant evaluation index" do
    migration.up

    expect(index_names).not_to include(redundant_index_name)
    covering = index_named(covering_index_name)
    expect(covering.columns).to eq(%w[facet_confidence_evaluation_id case_id])
    expect(covering.unique).to be(true)
    expect(index_names).to include("index_facet_confidence_evaluation_labels_on_recorded_by_id")
    expect(foreign_key_columns).to contain_exactly(
      [ "facet_confidence_evaluation_id", "facet_confidence_evaluations" ],
      [ "recorded_by_id", "users" ]
    )
    expect(row_security_forced?).to be(true)
  end

  it "preserves judgment rows across the repair" do
    evaluation_id = insert_evaluation
    insert_label(evaluation_id:, case_id: "corpus-case-1")
    insert_label(evaluation_id:, case_id: "corpus-case-2")
    snapshot = label_snapshot(evaluation_id)

    migration.up

    expect(label_snapshot(evaluation_id)).to eq(snapshot)
  end

  it "recreates the redundant index on rollback" do
    evaluation_id = insert_evaluation
    insert_label(evaluation_id:, case_id: "corpus-case-1")
    migration.up

    migration.down

    restored = index_named(redundant_index_name)
    expect(restored.columns).to eq(%w[facet_confidence_evaluation_id])
    expect(restored.unique).to be(false)
    expect(index_named(covering_index_name)).to be_present
    expect(label_snapshot(evaluation_id).length).to eq(1)
  end

  it "reapplies the removal after a rollback" do
    migration.up
    migration.down
    migration.up

    expect(index_names).not_to include(redundant_index_name)
    expect(index_names).to include(covering_index_name)
  end

  it "serves evaluation-scoped lookups from the covering composite index" do
    evaluation_id = insert_evaluation
    insert_label(evaluation_id:, case_id: "corpus-case-1")
    migration.up

    expect(covering_lookup_plan(evaluation_id)).to include(covering_index_name)
  end

  private

  def stage_redundant_index
    return if index_named(redundant_index_name)

    connection.add_index :facet_confidence_evaluation_labels, :facet_confidence_evaluation_id,
      name: redundant_index_name
  end

  def drop_redundant_index
    return unless index_named(redundant_index_name)

    connection.remove_index :facet_confidence_evaluation_labels, name: redundant_index_name
  end

  def index_names
    connection.indexes(:facet_confidence_evaluation_labels).map(&:name)
  end

  def index_named(name)
    refresh_label_catalog
    connection.indexes(:facet_confidence_evaluation_labels).find { |index| index.name == name }
  end

  def foreign_key_columns
    connection.foreign_keys(:facet_confidence_evaluation_labels)
      .map { |foreign_key| [ foreign_key.column, foreign_key.to_table ] }
  end

  def row_security_forced?
    connection.select_value(<<~SQL.squish)
      SELECT relforcerowsecurity FROM pg_class
      WHERE oid = to_regclass('facet_confidence_evaluation_labels')
    SQL
  end

  def covering_lookup_plan(evaluation_id)
    connection.transaction do
      connection.execute("SET LOCAL enable_seqscan = OFF")
      TenantContext.with_system_access do
        connection.explain(<<~SQL.squish)
          SELECT * FROM facet_confidence_evaluation_labels
          WHERE facet_confidence_evaluation_id = #{evaluation_id}
        SQL
      end
    end
  end

  def insert_evaluation
    # RLS is forced on this table even for its owner, so the raw insert runs
    # under the system-access context the application itself uses.
    TenantContext.with_system_access do
      connection.select_value(<<~SQL.squish)
        INSERT INTO facet_confidence_evaluations (
          issue_id, project_id, created_by_id, corpus_digest, corpus_path,
          corpus_version, model_version, rubric_version, status, created_at, updated_at
        ) VALUES (
          #{issue.id}, #{issue.project_id}, #{issue.project.created_by_id},
          'frozen-digest', 'corpus/manifest.json', 'v1', 'test-model', 'v1', 'labeling',
          CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
        ) RETURNING id
      SQL
    end
  end

  def insert_label(evaluation_id:, case_id:)
    TenantContext.with_system_access do
      connection.select_value(<<~SQL.squish)
        INSERT INTO facet_confidence_evaluation_labels (
          facet_confidence_evaluation_id, case_id, state, recorded_by_id, recorded_at,
          created_at, updated_at
        ) VALUES (
          #{evaluation_id}, #{connection.quote(case_id)}, 'labeled',
          #{issue.project.created_by_id}, CURRENT_TIMESTAMP,
          CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
        ) RETURNING id
      SQL
    end
  end

  def label_snapshot(evaluation_id)
    TenantContext.with_system_access do
      connection.select_all(<<~SQL.squish).to_a
        SELECT id, case_id, state, recorded_by_id
        FROM facet_confidence_evaluation_labels
        WHERE facet_confidence_evaluation_id = #{evaluation_id}
        ORDER BY id
      SQL
    end
  end

  # MigrationSpecHelpers#truncate_migration_test_data clears issues/projects
  # without first clearing the evaluation rows this spec inserts, which the
  # evaluations' foreign keys would reject; clear them first.
  def clear_evaluation_test_data
    delete_all_rows(:facet_confidence_evaluation_label_revisions)
    delete_all_rows(:facet_confidence_evaluation_labels)
    delete_all_rows(:facet_confidence_evaluations)
    truncate_migration_test_data
  end

  def delete_all_rows(table)
    connection.execute("DELETE FROM #{table}") if connection.table_exists?(table)
  end

  def refresh_label_catalog
    connection.schema_cache.clear_data_source_cache!(:facet_confidence_evaluation_labels)
  end
end
