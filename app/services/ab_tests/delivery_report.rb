# frozen_string_literal: true

module AbTests
  # Fixed-window, intention-to-treat counts. No quality-based winner selection.
  # @spec PROMPT-EVOLUTION-008
  class DeliveryReport
    def self.call(ab_test:, now: Time.current)
      new(ab_test, now).report
    end

    def initialize(test, now)
      @test = test
      @now = now
    end

    def report
      cohorts = test.ab_test_cohorts.includes(issue: :project).order(:id).map { |cohort| summarize(cohort) }
      variants = test.ab_test_variants.order(:id).map do |variant|
        rows = cohorts.select { |row| row[:variant_id] == variant.id }
        matured = rows.reject { |row| row[:observing] }
        merged = rows.select { |row| row[:merged_at] }
        { id: variant.id, control: variant.is_control?, implementation_version_id: variant.prompt_version_id,
          repair_version_id: variant.repair_prompt_version_id, cohorts: rows.size, merged: merged.size,
          observing: rows.count { |row| row[:observing] }, matured: matured.size,
          merged_within_window: matured.count { |row| row[:merged_at] },
          runs: rows.sum { |row| row[:runs] }, runs_per_issue: mean(rows, :runs),
          matured_runs_per_issue: mean(matured, :runs), runs_to_merge: mean(merged, :runs_to_merge),
          seconds_to_merge: mean(merged, :seconds_to_merge),
          seconds: rows.sum { |row| row[:seconds] }, tokens: rows.sum { |row| row[:tokens] },
          time_missing: rows.sum { |row| row[:time_missing] }, tokens_missing: rows.sum { |row| row[:tokens_missing] },
          failed_runs: rows.sum { |row| row[:failed_runs] } }
      end
      { ab_test_id: test.id, status: test.status, assignment_unit: "issue", observation_window_days: test.observation_window_days, as_of: now,
        variants: variants, cohorts: cohorts }
    end

    private

    attr_reader :test, :now

    def summarize(cohort)
      cutoff = [ now, cohort.observation_ends_at ].min
      runs = runs_by_cohort.fetch(cohort.id, []).select { |run| run.created_at <= cutoff }
      prs = pull_requests_for(runs)
        .select { |pr| pr.github_created_at.nil? || pr.github_created_at <= cutoff }
      merged_prs = prs.select { |pr| pr.pr_review_phase == "merged" }
      merged_at = merged_prs.filter_map(&:closed_at).select { |date| date <= cutoff }.min
      completed = runs.select { |run| run.completed_at && run.completed_at <= cutoff }
      timed = completed.select(&:duration_seconds)
      metered = completed.select { |run| run.tokens_input && run.tokens_output }
      outcome = if merged_at
        "merged"
      elsif merged_prs.any? { |pr| pr.closed_at.nil? }
        "merge_time_unavailable"
      elsif prs.any? { |pr| pr.github_created_at.nil? }
        "publication_time_unavailable"
      elsif prs.empty?
        "unpublished"
      elsif prs.all? { |pr| pr.github_state == "closed" && pr.closed_at && pr.closed_at <= cutoff }
        "closed_unmerged"
      else
        "open"
      end
      { id: cohort.id, issue_id: cohort.issue_id, issue_number: cohort.issue.github_number, issue_url: cohort.issue.github_url, variant_id: cohort.ab_test_variant_id,
        enrolled_at: cohort.enrolled_at, observation_ends_at: cohort.observation_ends_at,
        observing: now < cohort.observation_ends_at, outcome: outcome, merged_at: merged_at,
        runs: runs.size, failed_runs: completed.count { |run| AgentRun::FAILURE_STATUSES.include?(run.status) },
        runs_to_merge: merged_at && runs.count { |run| run.created_at <= merged_at },
        seconds_to_merge: merged_at && (merged_at - cohort.enrolled_at).to_i,
        seconds: timed.sum(&:duration_seconds), tokens: metered.sum { |run| run.tokens_input + run.tokens_output },
        time_missing: runs.size - timed.size, tokens_missing: runs.size - metered.size }
    end

    def runs_by_cohort
      @runs_by_cohort ||= AgentRun.joins(:ab_test_assignments)
        .where(ab_test_assignments: { ab_test_id: test.id }, created_at: observation_range).select(
          "agent_runs.id", "agent_runs.created_at", "agent_runs.completed_at", "agent_runs.status",
          "agent_runs.duration_seconds", "agent_runs.tokens_input", "agent_runs.tokens_output",
          "agent_runs.pull_request_number", "agent_runs.source_pull_request_number", "agent_runs.pull_request_url",
          "ab_test_assignments.ab_test_cohort_id"
        ).group_by(&:ab_test_cohort_id)
    end

    def pull_requests
      @pull_requests ||= begin
        runs = runs_by_cohort.values.flatten
        urls = runs.filter_map(&:pull_request_url).uniq
        numbers = runs.flat_map { |run| [ run.pull_request_number, run.source_pull_request_number ] }.compact.uniq
        prs = Issue.where(project_id: test.prompt.project_id, is_pull_request: true)
          .where(github_html_url: urls).or(Issue.where(project_id: test.prompt.project_id, is_pull_request: true, github_number: numbers))
          .select(:id, :github_number, :github_html_url, :pr_review_phase, :closed_at, :github_created_at, :github_state)
        numbers_by_pr = prs.group_by(&:github_number)
        unambiguous_numbers = numbers_by_pr.filter_map { |number, matches| [ number, matches.sole ] if matches.one? }.to_h
        { urls: prs.index_by { |pr| pull_request_url(pr) }, numbers: unambiguous_numbers }
      end
    end

    def pull_requests_for(runs)
      runs.flat_map do |run|
        if run.pull_request_url.present?
          pull_requests[:urls].values_at(run.pull_request_url)
        else
          pull_requests[:numbers].values_at(run.pull_request_number, run.source_pull_request_number)
        end
      end.compact.uniq
    end

    def pull_request_url(pr)
      pr.github_html_url.presence || "#{test.prompt.project.github_url}/pull/#{pr.github_number}"
    end

    def observation_range
      test.started_at..test.ab_test_cohorts.maximum(:observation_ends_at)
    end

    def mean(rows, key)
      return if rows.empty?

      rows.sum { |row| row.fetch(key) }.to_f / rows.size
    end
  end
end
