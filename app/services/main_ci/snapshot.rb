# frozen_string_literal: true

module MainCi
  # @spec MAIN-CI-001 MAIN-CI-002 MAIN-CI-006
  class Snapshot
    attr_reader :head, :runs

    def initialize(project:, client:, event: "push", sha: nil, policy: nil, head: nil)
      @policy = policy || Policy.new(project)
      @project = project
      @client = client
      @head = head || client.default_branch_head(project.full_name)
      @sha = sha || @head.fetch(:sha)
      @event = event
      @runs = client.full_verification_runs(project.full_name, sha: @sha, branch: @head.fetch(:branch), event: event)
    end

    def required_runs(workflows: @policy.workflows)
      return [] unless @policy.valid?

      runs.select do |run|
        workflows.include?(run[:path]) && run[:head_sha] == @sha &&
          run[:event] == @event && (@event != "push" || run[:head_branch] == head[:branch])
      end.group_by { |run| run[:path] }.values.map { |group| group.max_by { |run| run.fetch(:id) } }
    end

    def green?(workflows: @policy.workflows)
      !green_runs(workflows:).nil?
    end

    def green_runs(workflows: @policy.workflows)
      verified = required_runs(workflows:)
      return unless @policy.valid? && verified.size == workflows.size
      return unless verified.all? { |run| run[:status] == "completed" && run[:conclusion] == "success" }

      verified
    end

    def recent_failures
      recent = @client.full_verification_runs(@project.full_name, branch: head.fetch(:branch))
      recent.select do |run|
        @policy.workflows.include?(run[:path]) && run[:event] == "push" && run[:head_branch] == head[:branch]
      end.group_by { |run| [ run[:path], run[:head_sha] ] }.values.map { |group| group.max_by { |run| run.fetch(:id) } }
        .select { |run| run[:status] == "completed" && %w[failure timed_out cancelled action_required startup_failure].include?(run[:conclusion]) }
        .max_by { |run| run.fetch(:id) }.then { |run| run ? [ run ] : [] }
    end

    def failures
      required_runs.select { |run| run[:status] == "completed" && %w[failure timed_out cancelled action_required startup_failure].include?(run[:conclusion]) }
    end
  end
end
