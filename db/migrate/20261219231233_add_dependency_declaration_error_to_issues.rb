class AddDependencyDeclarationErrorToIssues < ActiveRecord::Migration[8.1]
  def change
    add_column :issues, :dependency_declaration_error, :text
  end
end
