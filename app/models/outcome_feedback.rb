# frozen_string_literal: true

# @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-002 OUTCOME-FEEDBACK-004 OUTCOME-FEEDBACK-005
class OutcomeFeedback < ApplicationRecord
  include TenantScoped

  TARGET_KINDS = %w[project feature criterion].freeze
  VOTES = %w[positive negative].freeze
  STATES = %w[active withdrawn].freeze

  belongs_to :project
  belongs_to :author, class_name: "User"
  belongs_to :feature_intent, optional: true
  has_many :histories, class_name: "OutcomeFeedbackHistory", dependent: :restrict_with_exception

  validates :target_kind, inclusion: { in: TARGET_KINDS }
  validates :target_key, :submitted_at, presence: true
  validates :target_key, :criterion_key, :criterion_revision, :implementation_revision, :acceptance_revision,
    length: { maximum: 255, allow_nil: true }
  validates :vote, inclusion: { in: VOTES }
  validates :state, inclusion: { in: STATES }
  validates :generation, numericality: { only_integer: true, greater_than: 0 }
  validate :scope_belongs_to_project

  def active? = state == "active"
  def withdrawn? = state == "withdrawn"

  private

  def scope_belongs_to_project
    return if feature_intent.blank? || feature_intent.project_id == project_id

    errors.add(:feature_intent, "must belong to the feedback project")
  end
end
