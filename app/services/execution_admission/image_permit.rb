# frozen_string_literal: true

module ExecutionAdmission
  # The persisted delivery identity is checked again at each external boundary.
  # @spec EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-006 EXECUTION-ADMISSION-009
  class ImagePermit
    attr_reader :reservation

    def self.for_delivery(build:, reservation_id:, generation:, job_id:)
      reservation = build.execution_reservations.find_by(id: reservation_id,
        kind: "review_dependency_image", state: "admitted", generation: generation,
        dispatch_job_id: job_id, started_at: nil)
      return unless reservation && !reservation.request_expired?

      new(reservation, job_id)
    end

    def initialize(reservation, job_id)
      @reservation = reservation
      @job_id = job_id
      @nonce = reservation.permit_nonce
    end

    def claim!(build, backend)
      @reservation.with_lock do
        return false unless @reservation.state == "admitted" && !@reservation.request_expired?

        build.with_lock do
          return false unless build.status == "queued" && build.receipt["attempt_consumed"] == false &&
            build.container_id.nil? && build.receipt["container_name"].blank?

          validate!(build, backend, starting: true)
          now = Time.current
          @reservation.update!(state: "running", started_at: now,
            execution_deadline_at: now + @reservation.execution_timeout_seconds)
          build.update!(status: "running", started_at: now,
            receipt: build.receipt.merge("ownership_token" => SecureRandom.hex(16),
              "network_intent" => "explicit_internet"))
          true
        end
      end
    end

    def verify!(build, backend)
      @reservation.reload
      build.reload
      raise ArgumentError, "Image execution ownership is no longer current" unless @reservation.state == "running" && build.status == "running"
      raise ArgumentError, "Image execution deadline expired" unless remaining.positive?

      validate!(build, backend)
    end

    def remaining
      [ @reservation.execution_deadline_at - Time.current, @reservation.execution_timeout_seconds ].min
    end

    def settle!(build)
      @reservation.with_lock do
        return unless @reservation.state == "running"

        verified = build.reload.receipt["cleanup_verified"] == true
        attributes = { state: verified ? "released" : "cleanup_pending" }
        attributes.merge!(completed_at: Time.current, cleanup_verified_at: Time.current) if verified
        @reservation.update!(attributes)
      end
    end

    private

    def validate!(build, backend, starting: false)
      unless @reservation.review_dependency_build_id == build.id &&
          @reservation.dispatch_job_id == @job_id && @reservation.permit_nonce == @nonce &&
          @reservation.source_identity == build.dependency_key &&
          ReviewDependencyImages::Manifest.new(build.manifest).key == build.dependency_key &&
          build.receipt["execution_identity"] == build.execution_identity &&
          @reservation.user_id == build.user_id && @reservation.container_host == backend.identifier &&
          @reservation.capacity_class == "background" && build.receipt["limits"] == ReviewDependencyBuild::LIMITS &&
          AdmitImage::PROFILE.all? { |key, value| @reservation.public_send(key) == value }
        raise ArgumentError, "Image execution permit does not match its source and profile"
      end
      raise Pundit::NotAuthorizedError unless build.user && ProjectPolicy.new(build.user, build.project).update?
      if starting
        if build.project.scheduler_paused_at || build.account.scheduler_paused_at
          raise ArgumentError, "Image scheduling paused"
        end
        unless FeatureFlags.enabled?(:central_execution_admission, project: build.project) &&
            FeatureFlags.enabled?(:prepared_review_dependency_builds, project: build.project)
          raise ArgumentError, "Image execution disabled"
        end
      end
    end
  end
end
