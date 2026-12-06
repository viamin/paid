# frozen_string_literal: true

module ExecutionAdmission
  # Cancellation never creates a replacement execution or renews approval.
  # @spec EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-008
  class CancelImage
    def self.call(build:, user:)
      raise Pundit::NotAuthorizedError unless ProjectPolicy.new(user, build.project).update?

      reservation = build.current_execution_reservation
      raise ArgumentError, "Image is not managed by execution admission" unless reservation

      cleanup = false
      reservation.with_lock do
        build.with_lock do
          return reservation if reservation.terminal?

          unspent = reservation.started_at.nil? && build.receipt["attempt_consumed"] == false &&
              build.container_id.nil? && build.receipt["container_name"].blank?
          now = Time.current
          if unspent
            reservation.update!(state: "cancelled", completed_at: now,
              cleanup_verified_at: now, defer_reason: "operator_cancelled")
            build.update!(status: "deferred", completed_at: now,
              receipt: build.receipt.merge("cleanup_verified" => true, "failure" => "operator_cancelled",
                "cancelled_by_user_id" => user.id))
          else
            unless %w[admitted running cleanup_pending].include?(reservation.state)
              raise ArgumentError, "Pre-admission resource ownership requires reconciliation"
            end

            reservation.update!(state: "cleanup_pending", defer_reason: "operator_cancelled")
            build.update!(receipt: build.receipt.merge("cancellation_requested_at" => now.utc.iso8601(6),
              "cancelled_by_user_id" => user.id))
            cleanup = build.container_id.present? || build.receipt["container_name"].blank?
          end
        end
      end
      if cleanup
        ReviewDependencyImages::Reconcile.call(build: build, user: user,
          backend: Containers.backend_for(reservation.container_host))
      end
      reservation.reload
    end
  end
end
