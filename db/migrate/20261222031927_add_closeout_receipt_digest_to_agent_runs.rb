# frozen_string_literal: true

class AddCloseoutReceiptDigestToAgentRuns < ActiveRecord::Migration[8.1]
  def change
    add_column :agent_runs, :closeout_receipt_digest, :string,
      comment: "Execution-time digest binding the retained closeout verification receipt."
  end
end
