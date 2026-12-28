# frozen_string_literal: true

# @spec PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-061
class AddSourceClosureRecoveryLimitsToProjects < ActiveRecord::Migration[8.1]
  def change
    add_column :projects, :source_closure_automatic_max_attempts, :integer,
      comment: "Optional automatic source-closure recovery claim limit per run; nil defaults to five."
    add_column :projects, :source_closure_operator_max_attempts, :integer,
      comment: "Optional operator source-closure recovery claim limit per run; nil defaults to five."
  end
end
