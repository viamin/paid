# frozen_string_literal: true

module ExecutionAdmission
  # Unstarted requests may release a promise, never an uncertain resource.
  # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-006
  class ReconcileRequests
    DISPATCH_STALE_AFTER = 5.minutes
    MAX_DISPATCH_RECOVERIES = 3

    def self.call
      candidates = TenantContext.with_system_access do
        ExecutionReservation.where(kind: "review_dependency_image", state: %w[requested waiting admitted], started_at: nil)
          .where("state = 'waiting' OR request_expires_at <= :now OR (state = 'admitted' AND last_dispatched_at <= :cutoff)",
            now: Time.current, cutoff: DISPATCH_STALE_AFTER.ago)
          .includes(:account, :project, :user, :review_dependency_build).order(:id).limit(100).to_a
      end
      candidates.each { |reservation| TenantContext.with(reservation.account) { reconcile(reservation) } }
    end

    def self.reconcile(reservation)
      reservation.with_lock do
        return unless ExecutionReservation::UNSTARTED_STATES.include?(reservation.state) && reservation.started_at.nil?

        build = reservation.review_dependency_build
        build.with_lock do
          expected_status = reservation.state == "admitted" ? "queued" : "pending_admission"
          unless build.status == expected_status && build.receipt["attempt_consumed"] == false &&
              build.container_id.nil? && build.receipt["container_name"].blank?
            reservation.update!(defer_reason: "cleanup_unverified")
            return
          end
          if reservation.request_expired?
            settle_unstarted(reservation, build, state: "expired", reason: "pending_expiry")
          elsif reservation.state == "admitted" && reservation.last_dispatched_at &&
              reservation.last_dispatched_at <= DISPATCH_STALE_AFTER.ago
            recover_delivery(reservation, build)
          elsif paused?(reservation)
            reservation.update!(state: "requested", defer_reason: "scheduling_paused") if reservation.state == "waiting"
          end
        end
      end
    end
    private_class_method :reconcile

    def self.recover_delivery(reservation, build)
      history = Array(build.receipt["dispatch_recoveries"])
      if history.size >= MAX_DISPATCH_RECOVERIES
        return settle_unstarted(reservation, build, state: "cancelled", reason: "dispatch_delivery_exhausted")
      end

      history << { "job_id" => reservation.dispatch_job_id,
        "admitted_at" => reservation.admitted_at&.utc&.iso8601(6), "recovered_at" => Time.current.utc.iso8601(6) }
      reservation.update!(state: "requested", admitted_at: nil, dispatch_job_id: nil,
        last_dispatched_at: nil, defer_reason: "unstarted_delivery_expired")
      build.update!(status: "pending_admission", completed_at: nil,
        receipt: build.receipt.merge("dispatch_recoveries" => history))
    end
    private_class_method :recover_delivery

    def self.settle_unstarted(reservation, build, state:, reason:)
      now = Time.current
      reservation.update!(state: state, completed_at: now, cleanup_verified_at: now, defer_reason: reason)
      build.update!(status: "deferred", completed_at: now,
        receipt: build.receipt.merge("cleanup_verified" => true, "failure" => reason))
    end
    private_class_method :settle_unstarted

    def self.paused?(reservation)
      reservation.project.scheduler_paused_at.present? || reservation.account.scheduler_paused_at.present? ||
        !FeatureFlags.enabled?(:central_execution_admission, project: reservation.project) ||
        !FeatureFlags.enabled?(:prepared_review_dependency_builds, project: reservation.project)
    end
    private_class_method :paused?
  end
end
