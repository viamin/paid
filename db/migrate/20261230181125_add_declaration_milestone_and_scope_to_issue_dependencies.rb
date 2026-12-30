# frozen_string_literal: true

class AddDeclarationMilestoneAndScopeToIssueDependencies < ActiveRecord::Migration[8.1]
  def change
    add_column :issue_dependencies, :declaration_milestone, :string, null: false, default: "acceptance",
      comment: "Typed prerequisite milestone required before the dependent may proceed."
    add_column :issue_dependencies, :declaration_scope, :text,
      comment: "Optional capability scope retained with the typed prerequisite declaration."
  end
end
