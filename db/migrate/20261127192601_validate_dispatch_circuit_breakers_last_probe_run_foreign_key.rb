# frozen_string_literal: true

# @spec POSTGRESQL-PERSISTENCE-048
class ValidateDispatchCircuitBreakersLastProbeRunForeignKey < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    validate_foreign_key :dispatch_circuit_breakers, :agent_runs, column: :last_probe_run_id
  end

  def down
  end
end
