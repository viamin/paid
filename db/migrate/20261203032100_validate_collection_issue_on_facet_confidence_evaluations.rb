# frozen_string_literal: true

class ValidateCollectionIssueOnFacetConfidenceEvaluations < ActiveRecord::Migration[8.1]
  def change
    validate_foreign_key :facet_confidence_evaluations, :issues, column: :collection_issue_id
  end
end
