# frozen_string_literal: true

# A project owner's decision on one bounded fresh attempt for an issue
# implementation stopped by the per-run time-limit guardrail. At most one
# `granted` row may exist per issue (see the partial unique index); every
# decision, granted or refused, is retained with the evidence inspected to
# reach it.
# @spec TIME-LIMIT-RECOVERY-001 TIME-LIMIT-RECOVERY-005
class TimeLimitRecoveryGrant < ApplicationRecord
  STATUSES = %w[granted refused].freeze
  REFUSAL_REASONS = %w[
    not_authorized allowance_exhausted no_time_limit_stop existing_active_run
    explicit_stop cost_budget_exhausted inventory_unavailable recoverable_work_present
  ].freeze

  belongs_to :account
  belongs_to :project
  belongs_to :issue
  belongs_to :agent_run, optional: true
  belongs_to :granted_by, class_name: "User"
  belongs_to :successor_agent_run, class_name: "AgentRun", optional: true

  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :reason, inclusion: { in: REFUSAL_REASONS }, allow_nil: true
  validate :granted_requires_successor
  validate :refused_requires_reason

  scope :granted, -> { where(status: "granted") }

  def granted? = status == "granted"
  def refused? = status == "refused"

  private

  def granted_requires_successor
    errors.add(:successor_agent_run, "is required when granted") if granted? && successor_agent_run_id.blank?
  end

  def refused_requires_reason
    errors.add(:reason, "is required when refused") if refused? && reason.blank?
  end
end
