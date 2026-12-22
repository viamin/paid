# frozen_string_literal: true

class AddPrReadyCycleToIssues < ActiveRecord::Migration[8.1]
  def change
    add_column :issues, :pr_ready_cycle_started_at, :datetime,
      comment: "First provider-ready observation for the current PR head"
    add_column :issues, :pr_ready_cycle_head_sha, :string, limit: 40,
      comment: "PR head observed ready; ordinary scans do not renew owner authority"
  end
end
