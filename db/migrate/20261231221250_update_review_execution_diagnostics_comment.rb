# frozen_string_literal: true

# Keeps the `review_execution_diagnostics` comment enumerating every fact the
# receipt retains. The receipt also carries the technical release condition that
# gates ordinary admission when a review ends before provider execution began
# (#6209), so the column comment must name it.
class UpdateReviewExecutionDiagnosticsComment < ActiveRecord::Migration[8.1]
  LEGACY_COMMENT = "Sanitized review execution receipt: selected route, terminal agent result, " \
    "publication attempt and proxy/upstream outcome. Retained after cleanup to diagnose missing " \
    "review publication (#5396)."

  CURRENT_COMMENT = "Sanitized review execution receipt: selected route, terminal agent result, " \
    "publication attempt and proxy/upstream outcome, plus the technical release condition when the " \
    "run ended before provider execution began. Retained after cleanup to diagnose missing review " \
    "publication (#5396)."

  def up
    change_column_comment :agent_runs, :review_execution_diagnostics, CURRENT_COMMENT
  end

  def down
    change_column_comment :agent_runs, :review_execution_diagnostics, LEGACY_COMMENT
  end
end
