# frozen_string_literal: true

# @spec AUTO-MERGE-022 AUTO-MERGE-023
class DesignDeliveryAuthorization < ApplicationRecord
  DESIGN_SCOPE_CRITERION = "The source issue requires design delivery only; no implementation or operating adoption remains in its scope."

  belongs_to :account
  belongs_to :project
  belongs_to :issue
  belongs_to :pull_request, class_name: "Issue"
  belongs_to :authorized_by, class_name: "User", optional: true

  attr_readonly :account_id, :project_id, :issue_id, :pull_request_id, :authorized_by_id,
    :repository, :repository_id, :head_sha, :intent_revision, :criteria
  validates :repository, :intent_revision, presence: true
  validates :head_sha, format: { with: /\A[0-9a-f]{40}\z/i }
  validate :valid_scope

  scope :unfinished, -> { where(revoked_at: nil, completed_at: nil) }

  def current?
    reload
    project.reload
    issue.reload
    pull_request.reload
    authorized_by.present? && ProjectPolicy.new(authorized_by.reload, project).delegate_merge? &&
      revoked_at.nil? && project.account_id == account_id &&
      [ issue, pull_request ].all? { |item| item.project_id == project_id } &&
      repository == project.full_name && repository_id == project.github_id &&
      intent_revision == PartialCloseouts::Assessment.intent_revision_for(issue)
  end

  def reviewed_scope
    criteria + [ DESIGN_SCOPE_CRITERION ]
  end

  private

  def valid_scope
    errors.add(:project, "must own both records") unless project &&
      project.account_id == account_id && [ issue, pull_request ].all? { |item| item&.project_id == project_id }
    errors.add(:issue, "must be a source issue") if issue&.is_pull_request?
    errors.add(:pull_request, "must be a pull request") unless pull_request&.is_pull_request?
    unless criteria.is_a?(Array) && criteria.size.between?(1, 50) &&
        criteria.all? { |criterion| criterion.is_a?(String) && criterion.present? && criterion.bytesize <= 4000 } && criteria.uniq == criteria
      errors.add(:criteria, "must contain distinct reviewed criteria")
    end
  end
end
