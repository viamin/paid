# frozen_string_literal: true

# @spec POSTGRESQL-PERSISTENCE-054
class ValidateProjectDelegationPosturesLevelConstraint < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    validate_check_constraint :project_delegation_postures, name: "chk_project_delegation_postures_level"
  end

  def down
  end
end
