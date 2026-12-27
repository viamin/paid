# frozen_string_literal: true

class AddCollectionIssueToFacetConfidenceEvaluations < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_reference :facet_confidence_evaluations, :collection_issue, index: { algorithm: :concurrently }, null: true,
      comment: "Open native child that currently owns the typed reference-collection prerequisite."
    add_foreign_key :facet_confidence_evaluations, :issues, column: :collection_issue_id, validate: false
  end
end
