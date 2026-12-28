# frozen_string_literal: true

# One observed price set for a model on one route, as published by one
# source at one observation time. Rows are versioned, not rewritten: a new
# observation appends a row, so any past as-of resolution stays
# reproducible. NIL components are missing prices; 0 is an observed zero.
# A cash (api/overage) row may carry every component missing — that is a
# recorded observation of incomplete pricing (OpenRouter publishes models
# without usable prices), which the lookup reports as incomplete rather
# than zero-cost, so nil-everywhere is legal evidence, not an invalid row.
#
# @spec MODEL-EVIDENCE-001
class LlmModelPrice < ApplicationRecord
  ROUTES = %w[openrouter direct subscription].freeze
  BILLING_KINDS = %w[api free subscription_quota overage].freeze
  DEFAULT_CURRENCY = "USD"
  DEFAULT_UNITS = "per_million_tokens"
  CASH_BILLING_KINDS = %w[api overage].freeze

  belongs_to :llm_model

  validates :route, presence: true, inclusion: { in: ROUTES }
  validates :billing_kind, presence: true, inclusion: { in: BILLING_KINDS }
  validates :currency, presence: true, length: { maximum: 10 }
  validates :units, presence: true, length: { maximum: 40 }
  validates :source, presence: true, length: { maximum: 40 }
  validates :observed_at, presence: true
  validates :input_price, :cached_input_price, :output_price,
    numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :retention_restriction, length: { maximum: 60 }, allow_nil: true
  validate :free_rows_have_no_charge
  validate :quota_rows_carry_no_cash_rate

  scope :by_route, ->(route) { where(route: route) }

  def expired?(as_of = Time.current)
    expires_at.present? && expires_at <= as_of
  end

  def cash?
    CASH_BILLING_KINDS.include?(billing_kind)
  end

  private

  def free_rows_have_no_charge
    return unless billing_kind == "free"

    errors.add(:base, "free route prices must be zero or missing") if [ input_price, cached_input_price, output_price ].any? { |p| p&.positive? }
  end

  def quota_rows_carry_no_cash_rate
    return unless billing_kind == "subscription_quota"

    errors.add(:base, "subscription quota rows carry quota terms, not cash rates") if [ input_price, cached_input_price, output_price ].any?(&:present?)
  end
end
