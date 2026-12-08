class AddSemanticUnavailableToDesignArtifactFindingStates < ActiveRecord::Migration[8.1]
  def up
    replace_state_constraint(
      "state IN ('missing_tree', 'partial_tree', 'stale_metadata', 'deferred', 'unverifiable', 'semantic_unavailable')"
    )
  end

  def down
    replace_state_constraint(
      "state IN ('missing_tree', 'partial_tree', 'stale_metadata', 'deferred', 'unverifiable')"
    )
  end

  private

  def replace_state_constraint(expression)
    remove_check_constraint :design_artifact_findings, name: "chk_design_artifact_findings_state"
    add_check_constraint :design_artifact_findings, expression, name: "chk_design_artifact_findings_state", validate: false
  end
end
