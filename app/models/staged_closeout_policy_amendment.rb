# frozen_string_literal: true

# A reviewed allowance change that intentionally does not mutate its mapping
# or the evidence bound to that mapping.
# @spec STAGED-CLOSEOUT-ADOPTION-021
class StagedCloseoutPolicyAmendment < ApplicationRecord
  belongs_to :account
  belongs_to :project
  belongs_to :staged_closeout_mapping
  belongs_to :reviewed_by, class_name: "User"

  validates :retry_policy, presence: true
  validate :scope_matches_mapping

  private

  def scope_matches_mapping
    return unless staged_closeout_mapping

    errors.add(:account, "must match the mapping") if account_id != staged_closeout_mapping.account_id
    errors.add(:project, "must match the mapping") if project_id != staged_closeout_mapping.project_id
  end
end
