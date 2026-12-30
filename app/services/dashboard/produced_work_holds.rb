# frozen_string_literal: true

module Dashboard
  # @spec EAGER-QUEUE-020
  # Rendering uses the admission predicate and local observations, never remote inventory.
  class ProducedWorkHolds
    def self.call(scope:, projects:)
      projects_by_id = projects.index_by(&:id)
      notices = Notification.where(account: projects.first.account, source: Issues::RecordProducedWorkHold::SOURCE,
        subject_type: "Issue", subject_id: scope.select(:id), resolved_at: nil).index_by(&:subject_id)
      diagnostics = {}
      scope.preload(:agent_runs).find_each do |issue|
        project = projects_by_id.fetch(issue.project_id)
        next unless Issues::EnqueueEligible.goal_for(issue, project:) == "create_pr"

        source = issue.auto_pick_create_pr_admission_hold(preloaded_runs: issue.agent_runs)
        next unless source

        metadata = notices[issue.id]&.metadata || {}
        current = metadata["source_run_id"] == source.id && metadata["source_updated_at"] == source.updated_at.utc.iso8601(6)
        reason = current ? metadata.fetch("reason") : "inspection_pending"
        diagnostics[issue.id] = {
          reason:, run_ids: [ source.id ],
          next_action: current ? notices.fetch(issue.id).description : Issues::RecordProducedWorkHold.next_action(reason)
        }
      end
      diagnostics
    end
  end
end
