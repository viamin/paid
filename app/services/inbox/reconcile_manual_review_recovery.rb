# frozen_string_literal: true

module Inbox
  # Clears only the source hold produced for a failed create_pr run after its
  # pull request leaves draft recovery. Failed-run history remains unchanged.
  # @spec OPERATOR-INBOX-002M
  class ReconcileManualReviewRecovery
    def self.call(...) = new(...).call

    def initialize(pull_request:)
      @pull_request = pull_request
    end

    def call
      source_issues.find_each do |source_issue|
        source_issue.with_lock do
          source_issue.update!(paid_state: "completed") if recovery_hold?(source_issue)
        end
      end
    end

    private

    attr_reader :pull_request

    def source_issues
      producers = pull_request.project.agent_runs.where(goal: "create_pr",
        pull_request_number: pull_request.github_number)
      Issue.where(id: pull_request.parent_issue_id).or(
        pull_request.project.issues.where(is_pull_request: false, id: producers.select(:issue_id))
      )
    end

    def recovery_hold?(source_issue)
      source_issue.paid_state == "manual_review" &&
        ManualReviewRecovery.create_pr_reason?(issue: source_issue, pull_request:) &&
        failed_create_pr_run?(source_issue)
    end

    def failed_create_pr_run?(source_issue)
      source_issue.agent_runs.where(
        goal: "create_pr",
        pull_request_number: pull_request.github_number,
        status: AgentRun::TERMINAL_FAILURE_STATUSES + [ "retried" ]
      ).exists?
    end
  end
end
