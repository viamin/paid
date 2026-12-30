# frozen_string_literal: true

class AddModelRequestToAgentRuns < ActiveRecord::Migration[8.1]
  def change
    add_column :agent_runs, :requested_model, :string, comment: "Explicit per-run model request; distinct from selected and executed models"
    add_column :agent_runs, :requested_model_source, :string, null: false, default: "automatic", comment: "Whether the run model request was automatic or explicitly authorized"
  end
end
