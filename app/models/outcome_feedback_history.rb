# frozen_string_literal: true

# @spec OUTCOME-FEEDBACK-002
class OutcomeFeedbackHistory < ApplicationRecord
  include TenantScoped

  EVENTS = %w[submitted withdrawn].freeze

  belongs_to :project
  belongs_to :outcome_feedback
  belongs_to :actor, class_name: "User"

  validates :event, inclusion: { in: EVENTS }
  validates :occurred_at, presence: true

  before_update :prevent_mutation
  before_destroy :prevent_mutation

  private

  def prevent_mutation
    raise ActiveRecord::ReadOnlyRecord, "outcome feedback history is append-only"
  end
end
