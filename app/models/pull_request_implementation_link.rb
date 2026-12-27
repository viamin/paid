# frozen_string_literal: true

class PullRequestImplementationLink < ApplicationRecord
  EVIDENCE_TYPES = %w[agent_run closing_reference github_development].freeze

  belongs_to :pull_request, class_name: "Issue"
  belongs_to :issue

  validates :evidence, inclusion: { in: EVIDENCE_TYPES }
  validate :pull_request_is_a_pull_request
  validate :same_project

  private

  def pull_request_is_a_pull_request
    errors.add(:pull_request, "must be a pull request") unless pull_request&.is_pull_request?
  end

  def same_project
    return if pull_request.blank? || issue.blank? || pull_request.project_id == issue.project_id

    errors.add(:issue, "must belong to the pull request project")
  end
end
