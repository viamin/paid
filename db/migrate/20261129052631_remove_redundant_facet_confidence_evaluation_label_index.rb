# frozen_string_literal: true

# PgHero reported idx_on_facet_confidence_evaluation_id_2126f02a77 as a
# duplicate index: it only carries facet_confidence_evaluation_id, whose
# lookups are already served by the leading column of the unique composite
# index idx_facet_confidence_evaluation_labels_case (#5542). Only the
# redundant index is removed; the covering index, the recorded-by index,
# the foreign keys, and application rows are untouched, and rollback
# recreates the removed index.
# @spec POSTGRESQL-PERSISTENCE-014
class RemoveRedundantFacetConfidenceEvaluationLabelIndex < ActiveRecord::Migration[8.1]
  REDUNDANT_INDEX_NAME = "idx_on_facet_confidence_evaluation_id_2126f02a77"
  COVERING_INDEX_NAME = "idx_facet_confidence_evaluation_labels_case"
  INDEX_COLUMNS = [ :facet_confidence_evaluation_id ].freeze

  disable_ddl_transaction!

  def up
    return unless redundant_index_present?

    remove_index :facet_confidence_evaluation_labels,
      name: REDUNDANT_INDEX_NAME, algorithm: :concurrently
  end

  def down
    return if redundant_index_present?

    add_index :facet_confidence_evaluation_labels, INDEX_COLUMNS,
      name: REDUNDANT_INDEX_NAME, algorithm: :concurrently
  end

  private

  def redundant_index_present?
    connection.indexes(:facet_confidence_evaluation_labels)
      .any? { |index| index.name == REDUNDANT_INDEX_NAME }
  end
end
