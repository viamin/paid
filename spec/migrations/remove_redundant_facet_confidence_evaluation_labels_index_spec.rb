# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261129120000_remove_redundant_facet_confidence_evaluation_labels_index")

# PgHero flagged idx_on_facet_confidence_evaluation_id_2126f02a77 on
# facet_confidence_evaluation_labels as a duplicate of the unique
# idx_facet_confidence_evaluation_labels_case index, which leads with the same
# facet_confidence_evaluation_id column. The migration removes only the
# redundant index, concurrently and outside a DDL transaction, while the
# covering index, the recorded_by index, both foreign keys, and application
# rows survive the whole remove/rollback/reapply cycle.
# @spec POSTGRESQL-PERSISTENCE-022 @spec FACET-CONFIDENCE-021
RSpec.describe RemoveRedundantFacetConfidenceEvaluationLabelsIndex, :aggregate_failures do
  self.use_transactional_tests = false

  let(:covering_index_name) { "idx_facet_confidence_evaluation_labels_case" }
  let(:recorded_by_index_name) { "index_facet_confidence_evaluation_labels_on_recorded_by_id" }

  let(:migration) { described_class.new }
  let(:connection) { ActiveRecord::Base.connection }
  # Mutable registry for the non-transactional teardown: the before hook
  # records what it created so the around hook can remove it child-first even
  # when an example fails partway through setup.
  let(:created) { {} }

  before do
    account = create(:account)
    judge = create(:user, :owner, account: account)
    project = create(:project, account: account, created_by: judge)
    issue = create(:issue, project: project)
    evaluation = FacetConfidenceEvaluation.create!(project: project, issue: issue, status: "labeling",
      corpus_path: "config/facets/assessment-corpus-manifest-v1.yml",
      corpus_digest: Digest::SHA256.hexdigest("corpus"),
      corpus_version: "facet-confidence-corpus-v1", rubric_version: "facet-confidence-v1",
      model_version: "claude-sonnet-4-6", created_by: judge)
    # A durable pending judgment row: the pending state carries no band
    # validations, so the row is exactly what a save/resume session leaves.
    label = evaluation.labels.create!(case_id: "FC-CORPUS-01", recorded_by: judge,
      recorded_at: Time.current, state: "pending")
    created.merge!(account: account, evaluation: evaluation, label: label, judge_id: judge.id)
  end

  around do |example|
    # CI loads the canonical schema, which no longer contains the legacy index
    # after this migration; stage it so every run exercises the removal the
    # PgHero finding describes.
    connection.execute(<<~SQL.squish)
      CREATE INDEX IF NOT EXISTS #{connection.quote_table_name(described_class::INDEX_NAME)}
      ON facet_confidence_evaluation_labels (facet_confidence_evaluation_id)
    SQL
    example.run
  ensure
    # Leave the catalog in its canonical post-migration state whether the
    # example ended rolled back or applied, then drop the staged rows
    # child-first (labels reference evaluations and the judging user).
    connection.execute("DROP INDEX IF EXISTS #{connection.quote_table_name(described_class::INDEX_NAME)}")
    remove_created_rows
  end

  it "removes only the redundant index and keeps covering-index lookup support" do
    expect(migration.disable_ddl_transaction).to be(true)

    migration.up

    expect(index_names).not_to include(described_class::INDEX_NAME)
    covering = index_definitions.fetch(covering_index_name)
    expect(covering.unique).to be(true)
    expect(covering.columns).to eq(%w[facet_confidence_evaluation_id case_id])
    expect(index_names).to include(recorded_by_index_name)
    expect(foreign_keys).to contain_exactly(
      [ "facet_confidence_evaluation_id", "facet_confidence_evaluations" ],
      [ "recorded_by_id", "users" ]
    )
    expect(label_row_intact?).to be(true)
    expect(covering_index_used_for_lookup?).to be(true)
  end

  it "restores the redundant index on rollback and removes it again on reapplication" do
    migration.up
    expect(index_names).not_to include(described_class::INDEX_NAME)

    migration.down

    restored = index_definitions.fetch(described_class::INDEX_NAME)
    expect(restored.unique).to be(false)
    expect(restored.columns).to eq(%w[facet_confidence_evaluation_id])
    expect(index_valid?(described_class::INDEX_NAME)).to be(true)
    expect(index_names).to include(covering_index_name)
    expect(label_row_intact?).to be(true)

    migration.up

    expect(index_names).not_to include(described_class::INDEX_NAME)
    expect(index_names).to include(covering_index_name)
    expect(label_row_intact?).to be(true)
  end

  private

  def remove_created_rows
    evaluation = created[:evaluation]
    if evaluation
      FacetConfidenceEvaluationLabel.where(facet_confidence_evaluation_id: evaluation.id).delete_all
      FacetConfidenceEvaluation.where(id: evaluation.id).delete_all
    end
    created[:account]&.destroy!
  end

  def index_names
    index_definitions.keys
  end

  def index_definitions
    connection.indexes(:facet_confidence_evaluation_labels).index_by(&:name)
  end

  def foreign_keys
    connection.foreign_keys(:facet_confidence_evaluation_labels).map { |fk| [ fk.column, fk.to_table ] }
  end

  def label_row_intact?
    label = created.fetch(:label)
    row = connection.select_one(<<~SQL.squish)
      SELECT case_id, state, recorded_by_id, facet_confidence_evaluation_id
      FROM facet_confidence_evaluation_labels
      WHERE id = #{connection.quote(label.id)}
    SQL

    row.present? &&
      row.fetch("case_id") == "FC-CORPUS-01" &&
      row.fetch("state") == "pending" &&
      row.fetch("recorded_by_id") == created.fetch(:judge_id) &&
      row.fetch("facet_confidence_evaluation_id") == created.fetch(:evaluation).id
  end

  def covering_index_used_for_lookup?
    evaluation_id = connection.quote(created.fetch(:evaluation).id)
    connection.transaction do
      connection.execute("SET LOCAL enable_seqscan = off")
      plan = connection.select_value(<<~SQL.squish)
        EXPLAIN (FORMAT JSON)
        SELECT id FROM facet_confidence_evaluation_labels
        WHERE facet_confidence_evaluation_id = #{evaluation_id}
      SQL
      plan.include?(covering_index_name)
    end
  end

  def index_valid?(name)
    connection.select_value(<<~SQL.squish)
      SELECT indisvalid FROM pg_index
      WHERE indexrelid = to_regclass(#{connection.quote(name)})
    SQL
  end
end
