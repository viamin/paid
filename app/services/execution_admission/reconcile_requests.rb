# frozen_string_literal: true

module ExecutionAdmission
  # Unstarted requests may release a promise, never an uncertain resource.
  # @spec EXECUTION-ADMISSION-002 EXECUTION-ADMISSION-006
  class ReconcileRequests
    def self.call
      candidates = TenantContext.with_system_access do
        ExecutionReservation.where(kind: "review_dependency_image", state: %w[requested waiting], started_at: nil)
          .where("state = 'waiting' OR request_expires_at <= ?", Time.current)
          .includes(:account, :project, :user, :review_dependency_build).order(:id).limit(100).to_a
      end
      candidates.each { |reservation| TenantContext.with(reservation.account) { reconcile(reservation) } }
    end

    def self.reconcile(reservation)
      reservation.with_lock do
        return unless %w[requested waiting].include?(reservation.state) && reservation.started_at.nil?

        build = reservation.review_dependency_build
        build.with_lock do
          unless build.status == "pending_admission" && build.container_id.nil? && build.receipt["container_name"].blank?
            reservation.update!(defer_reason: "cleanup_unverified")
            return
          end
          if reservation.request_expired?
            now = Time.current
            reservation.update!(state: "expired", completed_at: now, cleanup_verified_at: now,
              defer_reason: "pending_expiry")
            build.update!(status: "deferred", completed_at: now,
              receipt: build.receipt.merge("cleanup_verified" => true, "failure" => "pending_expiry"))
          elsif paused?(reservation)
            reservation.update!(state: "requested", defer_reason: "scheduling_paused") if reservation.state == "waiting"
          end
        end
      end
    end
    private_class_method :reconcile

    def self.paused?(reservation)
      reservation.project.scheduler_paused_at.present? || reservation.account.scheduler_paused_at.present? ||
        !FeatureFlags.enabled?(:central_execution_admission, project: reservation.project) ||
        !FeatureFlags.enabled?(:prepared_review_dependency_builds, project: reservation.project)
    end
    private_class_method :paused?
  end
end
