# frozen_string_literal: true

class AddPrerequisiteMergeCheckedAtToIssues < ActiveRecord::Migration[8.1]
  def change
    add_column :issues, :prerequisite_merge_checked_at, :datetime,
      comment: "Last historical prerequisite PR merge observation attempt; bounds retries and orders reconciliation batches."
  end
end
