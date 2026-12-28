# frozen_string_literal: true

module DeliveryTelemetry
  # @spec DELIVERY-TELEMETRY-006
  class PullRequestReport
    DEFAULT_LIMIT = 100
    RUN_COLUMNS = %i[id source_pull_request_number pull_request_number goal focus trigger_type status created_at
      queue_entered_at started_at completed_at review_posted_at expected_remote_head_sha result_commit_sha].freeze

    def self.call(project:, since: 14.days.ago, as_of: Time.current, limit: DEFAULT_LIMIT)
      new(project:, since:, as_of:, limit:).call
    end

    def initialize(project:, since:, as_of:, limit:)
      @project = project
      @since = since
      @as_of = as_of
      @limit = limit
    end

    def call
      candidates = project.issues.where(is_pull_request: true)
        .where("github_state = 'open' OR (pr_review_phase = 'merged' AND closed_at >= ?)", since)
        .select(:id, :github_number, :github_state, :github_created_at, :closed_at, :pr_review_phase,
          :pr_ready_cycle_started_at, :pr_ready_cycle_head_sha)
        .order(Arel.sql("(github_state = 'open') DESC"), github_updated_at: :desc, id: :desc)
        .limit(limit + 1).to_a
      issues = candidates.first(limit)
      numbers = issues.map(&:github_number)
      events = observations(numbers)
      runs = runs_by_number(numbers)
      merges = AutoMergeAttempt.where(project:, issue_id: issues.map(&:id), status: "merged")
        .where(attempted_at: ..as_of).group(:issue_id).minimum(:attempted_at)
      {
        project_id: project.id, since:, as_of:, truncated: candidates.size > limit,
        pull_requests: issues.map do |issue|
          key = RecordPullRequestObservation.subject_key(project.id, issue.github_number)
          pull_request_row(issue, events.fetch(key, []), runs.fetch(issue.github_number, []), merges[issue.id])
        end
      }
    end

    private

    attr_reader :project, :since, :as_of, :limit

    def observations(numbers)
      keys = numbers.map { |number| RecordPullRequestObservation.subject_key(project.id, number) }
      InboxHistoryEvent.where(account: project.account, project:, subject_key: keys, occurred_at: since..as_of)
        .order(:occurred_at, :id).group_by(&:subject_key)
    end

    def runs_by_number(numbers)
      scope = project.agent_runs.where(synthetic: false, goal: %w[create_pr review], created_at: since..as_of)
      scope.where(source_pull_request_number: numbers)
        .or(scope.where(source_pull_request_number: nil, pull_request_number: numbers))
        .select(*RUN_COLUMNS, Arel.sql("external_metadata ->> 'admitted_pr_head' AS admitted_pr_head"),
          Arel.sql("external_metadata ->> 'automatic_authorization' AS automatic_authorization"))
        .order(:created_at, :id).group_by { |run| run.source_pull_request_number || run.pull_request_number }
    end

    def pull_request_row(issue, events, runs, automatic_merge_at)
      merged_at = automatic_merge_at || (issue.closed_at if issue.pr_review_phase == "merged")
      {
        number: issue.github_number, state: issue.github_state, publication_at: issue.github_created_at,
        automatic_merge_at:, merged_at:, publication_to_merge_seconds: elapsed(issue.github_created_at, merged_at),
        ready_seen_at: issue.pr_ready_cycle_started_at, ready_head_sha: issue.pr_ready_cycle_head_sha,
        manual_followup_count: runs.count { |run| run.source_pull_request_number && explicit_manual?(run) },
        runs: runs.map { |run| run_row(run) },
        observed_intervals: observation_rows(events, merged_at || as_of)
      }
    end

    def run_row(run)
      run.attributes.symbolize_keys.slice(*RUN_COLUMNS).merge(
        head_sha: run.expected_remote_head_sha || run.admitted_pr_head,
        explicit_manual: explicit_manual?(run),
        queue_seconds: elapsed(run.queue_entered_at || run.created_at, run.started_at),
        execution_seconds: elapsed(run.started_at, run.completed_at)
      )
    end

    def explicit_manual?(run)
      run.manual? && run.automatic_authorization != "true"
    end

    def observation_rows(events, end_at)
      events.each_with_index.map do |event, index|
        next_at = events[index + 1]&.occurred_at || end_at
        {
          head_sha: event.revision, observed_at: event.occurred_at, outcome: event.result,
          observed_until: next_at, observed_seconds: elapsed(event.occurred_at, next_at),
          evidence: event.metadata
        }
      end
    end

    def elapsed(from, to)
      to - from if from && to && to >= from
    end
  end
end
