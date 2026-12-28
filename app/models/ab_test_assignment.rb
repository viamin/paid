# frozen_string_literal: true

class AbTestAssignment < ApplicationRecord
  belongs_to :ab_test
  belongs_to :ab_test_variant
  belongs_to :agent_run
  belongs_to :ab_test_cohort, optional: true

  validate :cohort_matches_assignment


  validates :agent_run_id, uniqueness: { scope: :ab_test_id }
  validate :ab_test_variant_matches_ab_test

  private

  def cohort_matches_assignment
    if ab_test&.issue_cohort? && ab_test_cohort.nil?
      errors.add(:ab_test_cohort, "is required for issue experiments")
    end
    return unless ab_test_cohort
    unless ab_test_cohort.ab_test_id == ab_test_id && ab_test_cohort.ab_test_variant_id == ab_test_variant_id &&
        ab_test_cohort.issue&.project_id == agent_run&.project_id
      errors.add(:ab_test_cohort, "must match the experiment, variant and project")
    end
  end


  def ab_test_variant_matches_ab_test
    return if ab_test_variant.nil? || ab_test.nil?

    if ab_test_variant.ab_test_id != ab_test_id
      errors.add(:ab_test_variant, "must belong to the same A/B test")
    end
  end
end
