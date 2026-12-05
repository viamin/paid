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
      AgentRun.where(issue_id: nil).where.not(dependency_bottleneck_priority_requested_at: nil)
        .update_all(dependency_bottleneck_priority_requested_at: nil)
      candidates = candidate_rows
      return if candidates.empty?

      active_ids = active_candidate_ids(candidates)
      refresh_markers(active_ids)
    end

    private

    attr_reader :now

    def candidates
      AgentRun.unclaimed.where(status: "queued", trigger_type: "automatic", goal: "create_pr", auto_pick: true,
        source_pull_request_number: nil, continuation_request_id: nil).where.not(issue_id: nil)
    end

    def candidate_rows
      candidates.pluck(:id, :issue_id, :project_id)
    end

    def active_candidate_ids(candidate_rows)
      project_ids = candidate_rows.map(&:last).uniq
      prerequisites = prerequisites_by_project(project_ids)
      delivery_issues = delivery_issue_ids_by_project(project_ids)
      ancestors = project_ids.to_h do |project_id|
        [ project_id, ancestors_of_delivery_issues(prerequisites[project_id], delivery_issues[project_id]) ]
      end
      candidate_rows.filter_map { |run_id, issue_id, project_id| run_id if ancestors[project_id].include?(issue_id) }
    end

    def prerequisites_by_project(project_ids)
      rows = IssueDependency.joins(:issue).where(issues: { project_id: project_ids }).where.not(depends_on_issue_id: nil)
        .excluding_parent_references
        .pluck("issues.project_id", :issue_id, :depends_on_issue_id)
      rows.group_by(&:first).transform_values do |project_rows|
        project_rows.group_by(&:second).transform_values { |edges| edges.map(&:last) }
      end
    end

    def delivery_issue_ids_by_project(project_ids)
      Issue.where(project_id: project_ids, is_pull_request: true, github_state: "open").where.not(parent_issue_id: nil)
        .pluck(:project_id, :parent_issue_id).group_by(&:first).transform_values { |rows| rows.map(&:last).to_set }
    end

    def ancestors_of_delivery_issues(prerequisites, delivery_issue_ids)
      prerequisites ||= {}
      delivery_issue_ids ||= Set.new
      frontier = delivery_issue_ids.flat_map { |issue_id| prerequisites.fetch(issue_id, []) }
      ancestors = Set.new
      until frontier.empty?
        current = frontier.pop
        next unless ancestors.add?(current)

        frontier.concat(prerequisites.fetch(current, []))
      end
      ancestors
    end

    def refresh_markers(active_ids)
      candidates.where(id: active_ids, dependency_bottleneck_priority_requested_at: nil)
        .update_all(dependency_bottleneck_priority_requested_at: now)
      candidates.where.not(dependency_bottleneck_priority_requested_at: nil).where.not(id: active_ids)
        .update_all(dependency_bottleneck_priority_requested_at: nil)
    end
  end
end
