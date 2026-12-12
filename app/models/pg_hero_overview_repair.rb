# frozen_string_literal: true

# One selected repair owns any number of independently observed findings.
# @spec RAILS-CONTROL-PLANE-033 RAILS-CONTROL-PLANE-034 RAILS-CONTROL-PLANE-043
class PgHeroOverviewRepair < ApplicationRecord
  ACCEPTANCE_STATUSES = %w[not_required pending satisfied].freeze

  self.table_name = "pghero_overview_repairs"

  belongs_to :project
  has_many :findings, class_name: "PgHeroOverviewFinding", foreign_key: :repair_id,
    inverse_of: :repair, dependent: :restrict_with_exception

  validates :database, :repair_key, :title, presence: true
  validates :repair_key, uniqueness: { scope: %i[project_id database] }
  validate :acceptance_evidence_is_explicit

  def finding_identities
    findings.order(:finding_key).map { |row| "#{row.database}/#{row.finding_key}" }
  end

  def acceptance_satisfied? = acceptance_evidence["status"] != "pending"

  def record_pending_acceptance!(requirement:, source:)
    return if acceptance_evidence["status"] == "satisfied" || requirement.blank?

    update!(acceptance_evidence: {
      "status" => "pending", "requirement" => requirement, "source" => source
    })
  end

  def record_acceptance!(kind:, reference:, recorded_at: Time.current)
    update!(acceptance_evidence: acceptance_evidence.slice("requirement", "source").merge(
      "status" => "satisfied", "kind" => kind, "reference" => reference,
      "recorded_at" => recorded_at.utc.iso8601(6)
    ))
  end

  private

  def acceptance_evidence_is_explicit
    status = acceptance_evidence&.fetch("status", nil)
    errors.add(:acceptance_evidence, "must record a supported status") unless ACCEPTANCE_STATUSES.include?(status)
    if status == "pending" && acceptance_evidence["requirement"].blank?
      errors.add(:acceptance_evidence, "must identify the outstanding requirement")
    end
    return unless status == "satisfied"
    return if acceptance_evidence["kind"].present? && acceptance_evidence["reference"].present?

    errors.add(:acceptance_evidence, "must identify the accepted evidence")
  end
end
