# frozen_string_literal: true

# @spec POSTGRESQL-PERSISTENCE-052
class ValidateFeatureIntentDecisionsSourceAgentRunForeignKey < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    validate_foreign_key :feature_intent_decisions, :agent_runs, column: :source_agent_run_id
  end

  def down
  end
end
