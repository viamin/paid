# frozen_string_literal: true

module DesignDeliveries
  # @spec AUTO-MERGE-024 PARTIAL-CLOSEOUT-077
  class Scope
    def initialize(authorization:, client:)
      @authorization, @client = authorization, client
    end

    def current?
      return false unless authorization.current?
      return false unless project.active? && !project.paused? && !project.quality_paused? && !project.scheduler_paused?
      return false unless project.account.active?
      return false if project.account.scheduler_paused? || project.upstream_pr_target?
      return false if issue.paused? || issue.reopen_review_pending? || pull_request_record.paused?
      return false if pull_request_record.held_for_review? || pull_request_record.auto_merge_skipped?
      return false if PullRequests::TechnicalMergeBlockers.blocked?(pull_request_record)
      return false unless Automation::FeatureActivation.phase_authorized?(project:, capability: "auto_merge", work_item: pull_request_record)

      remote_issue = client.issue(authorization.repository, issue.github_number)
      return false unless remote_issue.respond_to?(:title) && remote_issue.respond_to?(:body)
      return false unless authorization.intent_revision == PartialCloseouts::Assessment.intent_revision_for(remote_issue)

      remote_pr = pull_request
      return false unless remote_pr&.head && remote_pr.base&.repo
      if authorization.merged_sha.present?
        return false unless remote_pr.merged == true && remote_pr.merge_commit_sha == authorization.merged_sha
      end
      remote_pr.base.repo.id == authorization.repository_id && remote_pr.head.sha == authorization.head_sha &&
        (Array(remote_pr.labels).map { |label| label.respond_to?(:name) ? label.name : label.to_s } &
          [ Automation::Strategies::AutoMerge::HOLD_FOR_REVIEW_LABEL, Automation::Strategies::AutoMerge::SKIP_AUTO_MERGE_LABEL ]).empty?
    end

    def pull_request = client.pull_request(authorization.repository, pull_request_record.github_number)

    private

    attr_reader :authorization, :client
    def project = authorization.project
    def issue = authorization.issue
    def pull_request_record = authorization.pull_request
  end
end
