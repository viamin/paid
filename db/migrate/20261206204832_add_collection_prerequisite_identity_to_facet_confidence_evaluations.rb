# frozen_string_literal: true

class AddCollectionPrerequisiteIdentityToFacetConfidenceEvaluations < ActiveRecord::Migration[8.1]
  def change
    add_column :facet_confidence_evaluations, :collection_prerequisite_identity, :string,
      comment: "Typed prerequisite occurrence reconciled by this reference collection."
  end
end
