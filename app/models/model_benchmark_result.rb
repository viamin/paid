# frozen_string_literal: true

# One comparable coding-benchmark observation: a percentage on one named
# benchmark at one version and effort, for one evaluated model, from one
# source, on one date. A benchmark percentage is evidence on that benchmark;
# it is never a generic capability score and nothing writes it into
# LlmModel.capability_score.
#
# @spec MODEL-EVIDENCE-003
class ModelBenchmarkResult < ApplicationRecord
  MAX_EFFORT_LENGTH = 40

  belongs_to :llm_model
  belongs_to :reviewed_by, class_name: "User", optional: true

  validates :benchmark_name, presence: true, length: { maximum: 100 }
  validates :benchmark_version, presence: true, length: { maximum: 40 }
  validates :source, presence: true, length: { maximum: 60 }
  validates :evaluated_model, presence: true, length: { maximum: 200 }
  validates :effort, length: { maximum: MAX_EFFORT_LENGTH }, allow_nil: true
  validates :score, presence: true, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 100 }
  validates :evaluated_at, presence: true

  scope :for_effort, ->(effort) { where(effort: effort) }
  scope :for_as_of, ->(as_of) { where(evaluated_at: ..as_of).order(evaluated_at: :desc, id: :desc) }

  def reviewed?
    reviewed_at.present?
  end
end
