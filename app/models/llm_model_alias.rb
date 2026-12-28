# frozen_string_literal: true

# A dated alias→target mapping. Resolving an alias at an as-of time picks
# the mapping whose effectiveness window covers that time; later mappings
# never rewrite earlier ones, so historical resolutions stay reproducible.
#
# @spec MODEL-EVIDENCE-005
class LlmModelAlias < ApplicationRecord
  belongs_to :llm_model

  validates :alias_name, presence: true, length: { maximum: 200 }
  validates :source, presence: true, length: { maximum: 40 }
  validates :effective_from, presence: true
  validate :effective_window_is_ordered

  scope :by_name, ->(name) { where(alias_name: name) }
  scope :effective_at, ->(as_of) {
    where(effective_from: ..as_of)
      .where("effective_to IS NULL OR effective_to > ?", as_of)
      .order(effective_from: :desc, id: :desc)
  }

  private

  def effective_window_is_ordered
    return if effective_to.nil? || effective_from.nil?

    errors.add(:effective_to, "must be after effective_from") unless effective_to > effective_from
  end
end
