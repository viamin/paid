# frozen_string_literal: true

# @spec EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-007
class ReconcileImageExecutionsJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

  queue_as :maintenance
  self.perform_timeout = 60
  MAX_ATTEMPTS = 3
  BATCH_SIZE = 2

  good_job_control_concurrency_with(total_limit: 1, enqueue_limit: 1,
    key: "reconcile_image_executions")

  def perform
    candidates = TenantContext.with_system_access do
      ExecutionReservation.where(kind: "review_dependency_image", state: %w[running cleanup_pending])
        .where("execution_deadline_at <= :now OR defer_reason = 'operator_cancelled'", now: Time.current)
        .joins(:review_dependency_build)
        .where("COALESCE(review_dependency_builds.receipt->'automatic_cleanup_attempts', '0'::jsonb) IN ('0'::jsonb, '1'::jsonb, '2'::jsonb)")
        .includes(:account, :review_dependency_build).order(:execution_deadline_at, :id).limit(100).to_a
    end
    attempted = 0
    candidates.each do |reservation|
      TenantContext.with(reservation.account) do
        next unless claim_cleanup(reservation)

        attempted += 1
        reconcile(reservation)
      end
      break if attempted >= BATCH_SIZE
    end
  end

  private

  def claim_cleanup(reservation)
    reservation.with_lock do
      return false unless %w[running cleanup_pending].include?(reservation.state)

      build = reservation.review_dependency_build
      build.with_lock do
        return false unless build.current_execution_reservation&.id == reservation.id

        expired = reservation.execution_deadline_at && reservation.execution_deadline_at <= Time.current
        cancelled = reservation.defer_reason == "operator_cancelled" &&
          (build.container_id.present? || build.receipt["container_name"].blank?)
        return false unless expired || cancelled

        receipt = build.receipt
        count = Integer(receipt.fetch("automatic_cleanup_attempts", 0), exception: false)
        return false unless count && count.between?(0, MAX_ATTEMPTS - 1)
        return false if cooling_down?(receipt["automatic_cleanup_attempted_at"])

        reservation.update!(state: "cleanup_pending")
        build.update!(receipt: receipt.merge("automatic_cleanup_attempts" => count + 1,
          "automatic_cleanup_attempted_at" => Time.current.utc.iso8601(6)))
        true
      end
    end
  end

  def cooling_down?(last_attempt)
    last_attempt.present? && Time.iso8601(last_attempt) > 1.minute.ago
  rescue ArgumentError, TypeError
    true
  end

  def reconcile(reservation)
    build = reservation.review_dependency_build
    ReviewDependencyImages::Reconcile.reconcile_execution(build: build,
      backend: Containers.backend_for(reservation.container_host))
  rescue ApplicationJob::PerformTimeoutError
    raise
  rescue StandardError => error
    Rails.logger.warn(message: "execution_admission.cleanup_unverified",
      reservation_id: reservation.id, error_class: error.class.name)
  end
end
