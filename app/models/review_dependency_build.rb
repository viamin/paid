# frozen_string_literal: true

class ReviewDependencyBuild < ApplicationRecord
  MEMORY_BYTES = 3.gigabytes
  TIMEOUT_SECONDS = 2700
  LIMITS = { "memory_bytes" => MEMORY_BYTES, "cpu_quota" => 100_000, "pids" => 128, "timeout_seconds" => TIMEOUT_SECONDS }.freeze
  STATUSES = %w[pending_admission queued running deferred succeeded failed].freeze

  belongs_to :account
  belongs_to :project
  belongs_to :user, optional: true
  belongs_to :agent_image, optional: true
  has_many :execution_reservations, dependent: :restrict_with_error
  validates :dependency_key, :source_revision, :base_image, :container_host, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :dependency_key, uniqueness: { scope: :project_id }
  before_destroy :require_terminal_build
  validate :matching_tenant

  scope :active, lambda {
    where(status: %w[queued running]).or(
      where(status: "failed").where("receipt->>'cleanup_verified' IS DISTINCT FROM 'true'")
        .where("container_id IS NOT NULL OR receipt->>'container_name' IS NOT NULL")
    )
  }

  def execution_identity
    Digest::SHA256.hexdigest(JSON.generate([ account_id, project_id, user_id,
      source_revision, dependency_key, base_image, container_host ]))
  end

  def current_execution_reservation
    if association(:execution_reservations).loaded?
      execution_reservations.max_by(&:generation)
    else
      execution_reservations.order(generation: :desc).first
    end
  end

  # Capacity observes builds across tenants on the selected physical backend.
  def self.reserved_memory_for(host, observed_builds: {})
    builds = TenantContext.with_system_access { active.where(container_host: host).pluck(:id, :status, :container_id, :receipt) }
    builds.sum do |id, status, container_id, receipt|
      reserved = receipt_memory_bytes(receipt)
      observed = observed_builds[container_id]
      token = receipt.is_a?(Hash) ? receipt["ownership_token"] : nil
      next reserved unless status == "running" && container_id.present? && token.present? && observed.is_a?(Hash)
      next reserved unless observed[:build_id] == id.to_s && observed[:ownership_token] == token

      bytes = observed[:memory_bytes]
      bytes.is_a?(Integer) && bytes >= 0 ? [ reserved - bytes, 0 ].max : reserved
    end
  end

  def self.active_count(**filters)
    TenantContext.with_system_access { active.where(filters).count }
  end

  def self.requested_resources(**filters)
    receipts = TenantContext.with_system_access { active.where(filters).pluck(:receipt) }
    memory = receipts.sum { |receipt| receipt_memory_bytes(receipt) }
    { cpu_quota: receipts.size * 100_000, memory_bytes: memory, disk_bytes: receipts.size * 3.gigabytes }
  end

  def self.receipt_memory_bytes(receipt)
    limits = receipt.is_a?(Hash) ? receipt["limits"] : nil
    bytes = limits.is_a?(Hash) ? limits["memory_bytes"] : nil
    bytes.is_a?(Integer) && bytes.positive? ? bytes : MEMORY_BYTES
  end
  private_class_method :receipt_memory_bytes

  private

  def require_terminal_build
    unsettled = receipt["cleanup_verified"] != true && (container_id.present? || receipt["container_name"].present?)
    return unless %w[pending_admission queued running].include?(status) || unsettled

    errors.add(:base, "Dependency preparation must finish or be reconciled before deletion")
    throw :abort
  end

  def matching_tenant
    errors.add(:project, "must belong to the account") if project && project.account_id != account_id
    errors.add(:user, "must belong to the account") if user && user.account_id != account_id
    errors.add(:agent_image, "must belong to the account") if agent_image && agent_image.account_id != account_id
  end
end
