# frozen_string_literal: true

class AbTestVariant < ApplicationRecord
  belongs_to :ab_test
  belongs_to :prompt_version
  belongs_to :repair_prompt_version, class_name: "PromptVersion", optional: true

  has_many :ab_test_assignments, dependent: :destroy

  validates :sample_count, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :paired_versions
  validate :prompt_version_belongs_to_same_prompt
  validate :ab_test_variant_count_within_limit, on: :create

  # Updates aggregate metrics atomically. Validates score is within 0..1 to prevent
  # corrupted aggregates from invalid inputs. Prefer AbTests::RecordResult as the
  # public entry point — it handles assignment lookup, atomic claiming, and auto-completion.
  def record_quality_score!(score)
    Experiments::VariantScoreAggregator::ScoreValidations.validate!(score)

    with_lock do
      Experiments::VariantScoreAggregator.increment_for_score!(self, score)
      save!
    end
  end

  private

  def paired_versions
    return unless ab_test&.issue_cohort?

    if new_record? && !ab_test.draft?
      errors.add(:base, "variants must be configured before experiment start")
    end

    expected = Prompt.resolve("coding.pr_review_rebase", project: ab_test.prompt.project)
    unless repair_prompt_version && repair_prompt_version.prompt_id == expected&.id
      errors.add(:repair_prompt_version, "must belong to the project’s effective repair prompt")
    end
    [ prompt_version, repair_prompt_version ].compact.each do |version|
      errors.add(:base, "paired versions must be activatable") unless version.activatable?
    end
    if persisted? && (ab_test.status != "draft" || ab_test.ab_test_cohorts.exists?) &&
        (will_save_change_to_prompt_version_id? || will_save_change_to_repair_prompt_version_id? || will_save_change_to_ab_test_id? || will_save_change_to_is_control?)
      errors.add(:base, "paired versions are frozen after experiment start")
    end
  end

  def prompt_version_belongs_to_same_prompt
    return if prompt_version.nil? || ab_test.nil?

    if prompt_version.prompt_id != ab_test.prompt_id
      errors.add(:prompt_version, "must belong to the same prompt as the A/B test")
    end
  end

  def ab_test_variant_count_within_limit
    return if ab_test.nil?

    max_allowed = AbTest::MAX_VARIANTS + 1 # +1 for control
    if ab_test.ab_test_variants.count >= max_allowed
      errors.add(:base, "A/B test cannot have more than #{AbTest::MAX_VARIANTS} variants plus control")
    end
  end
end
