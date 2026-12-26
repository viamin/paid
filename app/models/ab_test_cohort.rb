# frozen_string_literal: true

class AbTestCohort < ApplicationRecord
  belongs_to :ab_test
  belongs_to :ab_test_variant
  belongs_to :issue
  has_many :ab_test_assignments, dependent: :destroy

  validates :issue_id, uniqueness: { scope: :ab_test_id }
  validates :enrolled_at, :observation_ends_at, presence: true
  validate :cohort_identity

  private

  def cohort_identity
    unless ab_test&.issue_cohort? && ab_test_variant&.ab_test_id == ab_test_id &&
        issue&.project_id == ab_test.prompt.project_id
      errors.add(:base, "cohort must match the experiment’s project and variant")
    end
    if persisted? && (changed & %w[ab_test_id ab_test_variant_id issue_id enrolled_at observation_ends_at]).any?
      errors.add(:base, "cohort enrollment is immutable")
    end
  end
end
