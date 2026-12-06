# frozen_string_literal: true

# @spec QUALITY-LOOPS-010
class AddRunBeforeCommitToPreCommitRequirements < ActiveRecord::Migration[8.1]
  def change
    add_column :pre_commit_requirements, :run_before_commit, :boolean, default: true, null: false, comment: "False leaves the recipe available for authorized acceptance without ordinary commit execution."
  end
end
