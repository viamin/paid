# frozen_string_literal: true

class PromptVersion < ApplicationRecord
  IMMUTABLE_ATTRIBUTES = %w[template version prompt_id created_by_user_id parent_version_id variables system_prompt created_by change_notes].freeze

  REVIEW_STATUSES = %w[pending approved rejected].freeze

  belongs_to :prompt
  belongs_to :created_by_user, class_name: "User", optional: true
  belongs_to :parent_version, class_name: "PromptVersion", optional: true
  belongs_to :reviewed_by_user, class_name: "User", optional: true

  has_many :agent_runs, dependent: :nullify
  has_many :ab_test_variants, dependent: :restrict_with_error
  has_many :repair_ab_test_variants, class_name: "AbTestVariant", foreign_key: :repair_prompt_version_id, dependent: :restrict_with_error
  has_many :quality_metrics, dependent: :nullify
  has_many :llm_output_metrics, dependent: :nullify
  has_many :configuration_bundles, dependent: :nullify

  validates :version, presence: true,
    numericality: { only_integer: true, greater_than: 0 },
    uniqueness: { scope: :prompt_id }
  validates :template, presence: true
  validates :review_status, inclusion: { in: REVIEW_STATUSES }, allow_nil: true

  validate :immutable_content_after_creation, on: :update

  scope :active, -> { where(retired_at: nil) }
  scope :retired, -> { where.not(retired_at: nil) }
  scope :activatable, -> { where(review_status: nil).or(where(review_status: "approved")) }
  scope :pending_review, -> { where(review_status: "pending") }
  scope :approved, -> { where(review_status: "approved") }
  scope :rejected, -> { where(review_status: "rejected") }
  scope :awaiting_review, -> { pending_review }

  def retired?
    retired_at.present?
  end

  def active?
    !retired?
  end

  # Renders the template by interpolating variables in a single pass.
  # Values that themselves contain `{{other_var}}` substrings are NOT
  # re-substituted (no gsub-ordering bug).
  #
  # @param vars [Hash] Variable name-value pairs to interpolate
  # @return [String] The rendered template
  # An optional block transforms the template before variable interpolation.
  def render(vars = {})
    source = block_given? ? yield(template) : template
    Prompts::Render.interpolate(source, vars)
  end

  def pending_review?
    review_status == "pending"
  end

  def approved?
    review_status == "approved"
  end

  def rejected?
    review_status == "rejected"
  end

  # True when this version participates in the review workflow (was created
  # while the prompt's review gate was enabled), regardless of outcome.
  def under_review?
    review_status.present?
  end

  def activatable?
    !under_review? || approved?
  end

  private

  def immutable_content_after_creation
    if (changes.keys & IMMUTABLE_ATTRIBUTES).any?
      errors.add(:base, "prompt version content fields are immutable after creation")
    end
  end
end
