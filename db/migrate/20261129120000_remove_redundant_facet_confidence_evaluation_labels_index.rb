# frozen_string_literal: true

# PgHero flagged idx_on_facet_confidence_evaluation_id_2126f02a77 on
# facet_confidence_evaluation_labels as a duplicate: the unique
# idx_facet_confidence_evaluation_labels_case index leads with the same
# facet_confidence_evaluation_id column, so the single-column index only
# duplicated its coverage while adding write-maintenance overhead. Drop only
# the redundant index, concurrently and outside a DDL transaction; the
# covering index keeps every evaluation-scoped lookup and the
# one-row-per-case constraint (FACET-CONFIDENCE-021). Rollback restores the
# removed index for environments that need it back.
# @spec POSTGRESQL-PERSISTENCE-022 @spec FACET-CONFIDENCE-021
class RemoveRedundantFacetConfidenceEvaluationLabelsIndex < ActiveRecord::Migration[8.1]
  INDEX_NAME = "idx_on_facet_confidence_evaluation_id_2126f02a77"

  disable_ddl_transaction!

  def up
    remove_index :facet_confidence_evaluation_labels, name: INDEX_NAME,
      algorithm: :concurrently, if_exists: true
  end

  def down
    add_index :facet_confidence_evaluation_labels, :facet_confidence_evaluation_id,
      name: INDEX_NAME, algorithm: :concurrently, if_not_exists: true
  end
end
