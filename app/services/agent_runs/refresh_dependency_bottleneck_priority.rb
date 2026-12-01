# frozen_string_literal: true

require "set"

module AgentRuns
  # Refreshes a revocable ordering marker from the locally synced dependency graph.
  # It has no admission, claim, or execution-authority side effect.
  # @spec QUEUE-TIER-011
  class RefreshDependencyBottleneckPriority
    def self.call(...) = new(...).call

    def initialize(now: Time.current)
      @now = now
    end

    def call
      candidates_by_project.each { |project, runs| refresh_project(project, runs) }
    end

    private

    attr_reader :now

    def candidates_by_project
      AgentRun.unclaimed.where(status: "queued", trigger_type: "automatic", goal: "create_pr", auto_pick: true,
        source_pull_request_number: nil, continuation_request_id: nil).includes(:project, :issue).to_a
        .select { |run| run.issue_id.present? }.group_by(&:project)
    end

    def refresh_project(project, runs)
      prerequisites = IssueDependency.joins(:issue).where(issue_id: project.issues.select(:id)).where.not(depends_on_issue_id: nil)
        .excluding_parent_references
        .pluck(:issue_id, :depends_on_issue_id).group_by(&:first).transform_values { |edges| edges.map(&:last) }
      delivery_issue_ids = project.issues.where(is_pull_request: true, github_state: "open")
        .where.not(parent_issue_id: nil).pluck(:parent_issue_id).to_set
      delivery_ancestor_issue_ids = ancestors_of_delivery_issues(prerequisites, delivery_issue_ids)

      runs.each { |run| update_marker(run, delivery_ancestor_issue_ids.include?(run.issue_id)) }
    end

    def ancestors_of_delivery_issues(prerequisites, delivery_issue_ids)
      frontier = delivery_issue_ids.flat_map { |issue_id| prerequisites.fetch(issue_id, []) }
      ancestors = Set.new
      until frontier.empty?
        current = frontier.pop
        next unless ancestors.add?(current)

        frontier.concat(prerequisites.fetch(current, []))
      end
      ancestors
    end

    def update_marker(run, active)
      return if active == run.dependency_bottleneck_priority_requested_at.present?

      run.update_column(:dependency_bottleneck_priority_requested_at, active ? now : nil)
    end
  end
end
