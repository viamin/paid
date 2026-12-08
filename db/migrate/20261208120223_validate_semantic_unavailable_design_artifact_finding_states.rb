class ValidateSemanticUnavailableDesignArtifactFindingStates < ActiveRecord::Migration[8.1]
  def change
    validate_check_constraint :design_artifact_findings, name: "chk_design_artifact_findings_state"
  end
end
