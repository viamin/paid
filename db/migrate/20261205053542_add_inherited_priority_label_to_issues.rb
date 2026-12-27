# frozen_string_literal: true

class AddInheritedPriorityLabelToIssues < ActiveRecord::Migration[8.1]
  def change
    add_column :issues, :inherited_priority_label, :string
  end
end
