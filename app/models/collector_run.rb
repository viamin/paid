# frozen_string_literal: true

class CollectorRun < ApplicationRecord
  class ContainerLeaseUnavailable < StandardError; end

  # The run's current lease, in the same token/expires_at shape as a preserved
  # CollectorContainerLease row.
  ContainerLease = Data.define(:token, :expires_at)

  CONTAINER_LEASE_DURATION = 10.minutes
  STATUSES = %w[pending running completed failed stale skipped].freeze

  belongs_to :project_version

  has_many :knowledge_artifacts, dependent: :destroy
  has_many :collector_container_leases, dependent: :destroy

  validates :collector_type, presence: true, length: { maximum: 100 }
  validates :status, presence: true, inclusion: { in: STATUSES }

  scope :by_status, ->(status) { where(status: status) }
  scope :completed, -> { where(status: "completed") }
  scope :failed, -> { where(status: "failed") }
  scope :running, -> { where(status: "running") }
  scope :skipped, -> { where(status: "skipped") }

  def mark_running!
    update!(
      status: "running",
      started_at: Time.current,
      completed_at: nil,
      duration_ms: nil,
      artifacts_count: nil,
      error_message: nil
    )
  end

  def mark_completed!(count:)
    now = Time.current
    update!(
      status: "completed",
      completed_at: now,
      duration_ms: started_at ? ((now - started_at) * 1000).to_i : nil,
      artifacts_count: count,
      error_message: nil,
      progress_cursor: nil
    )
  end

  def mark_failed!(error:)
    now = Time.current
    update!(
      status: "failed",
      completed_at: now,
      duration_ms: started_at ? ((now - started_at) * 1000).to_i : nil,
      error_message: error
    )
  end

  def mark_skipped!(reason:, artifacts_count: 0)
    now = Time.current
    update!(
      status: "skipped",
      completed_at: now,
      duration_ms: started_at ? ((now - started_at) * 1000).to_i : nil,
      artifacts_count: artifacts_count,
      error_message: reason
    )
  end

  # @spec KNOWLEDGE-019
  def acquire_container_lease!(host:, now: Time.current)
    with_lock do
      if container_lease_expires_at && container_lease_expires_at > now
        raise ContainerLeaseUnavailable, "collector container lease is still active"
      end

      preserve_expired_container_lease!
      token = SecureRandom.uuid
      update!(container_lease_token: token, container_lease_host: host,
        container_lease_expires_at: now + CONTAINER_LEASE_DURATION)
      token
    end
  end

  # @spec KNOWLEDGE-019
  def renew_container_lease!(token:, now: Time.current)
    with_lock do
      return false unless container_lease_token == token && container_lease_expires_at && container_lease_expires_at > now

      update!(container_lease_expires_at: now + CONTAINER_LEASE_DURATION)
      true
    end
  end

  # @spec KNOWLEDGE-019
  def release_container_lease!(token:)
    with_lock do
      return false unless container_lease_token == token

      update!(container_lease_token: nil, container_lease_host: nil, container_lease_expires_at: nil)
      true
    end
  end

  # @spec KNOWLEDGE-019
  def container_lease_for(token:, host:)
    if container_lease_token == token && container_lease_host == host && container_lease_expires_at.present?
      return ContainerLease.new(token:, expires_at: container_lease_expires_at)
    end

    collector_container_leases.find_by(token:, host:)
  end

  def remove_container_lease!(token:)
    if container_lease_token == token
      update!(container_lease_token: nil, container_lease_host: nil, container_lease_expires_at: nil)
    else
      collector_container_leases.find_by(token:)&.destroy!
    end
  end

  # A run still pending was never taken over by its collector. Failing it keeps
  # the version retryable for the staleness detector instead of in flight.
  # @spec KNOWLEDGE-019
  def mark_failed_unless_started!(error:)
    with_lock { mark_failed!(error:) if status == "pending" }
  end

  private

  def preserve_expired_container_lease!
    return unless container_lease_token.present? && container_lease_host.present? && container_lease_expires_at.present?

    collector_container_leases.create!(
      token: container_lease_token,
      host: container_lease_host,
      expires_at: container_lease_expires_at
    )
  end
end
