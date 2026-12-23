# frozen_string_literal: true

class AddCiRetryReceiptToIssues < ActiveRecord::Migration[8.1]
  def change
    add_column :issues, :ci_retry_receipt, :jsonb
  end
end
