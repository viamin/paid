# frozen_string_literal: true

# @spec QUEUE-TIER-011
class AddDependencyBottleneckCandidateIndexToAgentRuns < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_index :agent_runs, [ :project_id, :issue_id, :id ],
      name: "idx_agent_runs_dependency_bottleneck_candidates",
      where: "status = 'queued' AND temporal_workflow_id IS NULL AND synthetic = false " \
        "AND trigger_type = 'automatic' AND goal = 'create_pr' AND auto_pick = true " \
        "AND source_pull_request_number IS NULL AND continuation_request_id IS NULL AND issue_id IS NOT NULL",
      algorithm: :concurrently
  end
end
