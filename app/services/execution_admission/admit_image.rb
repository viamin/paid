# frozen_string_literal: true

module ExecutionAdmission
  # Admission runs inside the ordinary dispatcher's capacity lock.
  # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-003 EXECUTION-ADMISSION-009
  class AdmitImage
    class UnavailableRequest < StandardError; end

    PROFILE = {
      profile_name: "review_dependency_image", profile_version: 1,
      cpu_quota: 100_000, memory_bytes: ReviewDependencyBuild::MEMORY_BYTES,
      disk_bytes: 3.gigabytes, concurrency_units: 1, pids_limit: 128,
      execution_timeout_seconds: ReviewDependencyBuild::TIMEOUT_SECONDS
    }.freeze

    def self.call(reservation: nil)
      new.call(reservation: reservation)
    end

    def self.requests(excluded_ids: [])
      return [] unless ReviewDependencyBuild.active_count.zero?

      candidates = TenantContext.with_system_access do
        ExecutionReservation.where(kind: "review_dependency_image", state: %w[requested waiting], started_at: nil)
          .where("request_expires_at > ?", Time.current).where.not(id: excluded_ids)
          .includes(:account, :project, :user, :review_dependency_build)
          .order(:priority, :requested_at, :id).limit(100).to_a
      end
      candidates.select do |entry|
        entry.project.scheduler_paused_at.nil? && entry.account.scheduler_paused_at.nil? &&
          FeatureFlags.enabled?(:central_execution_admission, project: entry.project) &&
          FeatureFlags.enabled?(:prepared_review_dependency_builds, project: entry.project)
      end
    end

    def call(reservation: nil)
      require_dispatch_lock!
      return unless ReviewDependencyBuild.active_count.zero?

      reservation ||= self.class.requests.first
      return unless reservation

      TenantContext.with(reservation.account) { admit(reservation) }
    rescue Pundit::NotAuthorizedError
      TenantContext.with(reservation.account) { cancel_unstarted_request(reservation) }
    rescue UnavailableRequest => error
      reason = AgentRun::ErrorMessageSanitizer.call(text: error.message).truncate(255)
      TenantContext.with(reservation.account) { cancel_unstarted_request(reservation, reason: reason) }
    rescue ReviewDependencyImages::Prepare::DeferredError => error
      TenantContext.with(reservation.account) { park_unstarted_request(reservation, error.message) }
    end

    private

    def cancel_unstarted_request(reservation, reason: "request_authorization_revoked")
      reservation.with_lock do
        next unless ExecutionReservation::UNSTARTED_STATES.include?(reservation.state) && reservation.started_at.nil?

        build = reservation.review_dependency_build
        build.with_lock do
          unless build.status == "pending_admission" && build.receipt["attempt_consumed"] == false &&
              build.container_id.nil? && build.receipt["container_name"].blank?
            reservation.update!(defer_reason: "cleanup_unverified")
            next :waiting
          end
          now = Time.current
          reservation.update!(state: "cancelled", completed_at: now,
            defer_reason: reason, cleanup_verified_at: now)
          build.update!(status: "deferred", completed_at: now,
            receipt: build.receipt.merge("cleanup_verified" => true, "failure" => reason))
          :cancelled
        end
      end
    end

    def park_unstarted_request(reservation, reason)
      reservation.with_lock do
        return unless %w[requested waiting].include?(reservation.state) && reservation.started_at.nil?

        reservation.update!(state: "requested",
          defer_reason: AgentRun::ErrorMessageSanitizer.call(text: reason).truncate(255))
        :parked
      end
    end

    def require_dispatch_lock!
      key = ProcessRunQueueJob::ADVISORY_LOCK_KEY
      held = ApplicationRecord.connection.select_value(<<~SQL)
        SELECT EXISTS (
          SELECT 1 FROM pg_locks WHERE pid = pg_backend_pid() AND locktype = 'advisory'
          AND classid = 0 AND objid = #{key} AND objsubid = 1 AND granted
        )
      SQL
      raise ArgumentError, "Shared queue admission lock is required" unless held
    end

    def admit(reservation)
      delivery = nil
      result = reservation.with_lock do
        next unless %w[requested waiting].include?(reservation.state) && !reservation.request_expired?

        build = reservation.review_dependency_build
        build.with_lock do
          begin
            backend = Containers.backend_for(reservation.container_host)
          rescue ArgumentError, KeyError => error
            raise UnavailableRequest, "Image backend is unavailable: #{error.class.name}"
          end
          validate_request!(reservation, build, backend)
          release_displaced_claim(reservation)
          reservation.update!(state: "waiting") if reservation.state == "requested"
          begin
            decision = ReviewDependencyImages::Prepare.ensure_capacity!(project: reservation.project,
              user: reservation.user, backend: backend, execution_reservation: reservation)
          rescue ReviewDependencyImages::Prepare::DeferredError => error
            reservation.update!(defer_reason: AgentRun::ErrorMessageSanitizer.call(text: error.message).truncate(255))
            next :waiting
          end
          delivery = BuildReviewDependencyImageJob.new(build.id, reservation.id, reservation.generation)
          now = Time.current
          reservation.update!(state: "admitted", admitted_at: now, dispatch_job_id: delivery.job_id,
            last_dispatched_at: now, defer_reason: nil)
          build.update!(status: "queued", receipt: build.receipt.merge("queued_at" => now.utc.iso8601(6),
            "attempt_consumed" => false, "execution_reservation_id" => reservation.public_id,
            "execution_identity" => build.execution_identity,
            "admission" => decision.slice(:allowed, :reason, :mode, :selected_host).stringify_keys))
          Accounts::RecordActivity.call(account: reservation.account, actor: reservation.user, subject: build,
            action: "review_dependencies.prepared", metadata: { dependency_key: build.dependency_key })
          :admitted
        end
      end
      ActiveRecord.after_all_transactions_commit { delivery.enqueue } if delivery
      result
    end

    def release_displaced_claim(selected)
      displaced = TenantContext.with_system_access do
        ExecutionReservation.promised.where(container_host: selected.container_host,
          capacity_class: selected.capacity_class).where.not(id: selected.id)
          .includes(:account, :review_dependency_build).to_a
      end
      displaced.each do |reservation|
        TenantContext.with(reservation.account) do
          reservation.with_lock do
            next unless reservation.state == "waiting"

            build = reservation.review_dependency_build
            unless reservation.kind == "review_dependency_image" && reservation.started_at.nil? && build
              raise ReviewDependencyImages::Prepare::DeferredError, "Build deferred: prior waiting owner requires reconciliation"
            end
            build.with_lock do
              unless build.current_execution_reservation&.id == reservation.id && build.status == "pending_admission" &&
                  build.receipt["attempt_consumed"] == false && build.container_id.nil? && build.receipt["container_name"].blank?
                raise ReviewDependencyImages::Prepare::DeferredError, "Build deferred: prior image claim cleanup is unverified"
              end
              reservation.update!(state: "requested", defer_reason: "shared_selection_changed")
            end
          end
        end
      end
    end

    def validate_request!(reservation, build, backend)
      raise Pundit::NotAuthorizedError unless reservation.user && ProjectPolicy.new(reservation.user, reservation.project).update?
      raise ArgumentError, "Image owner is not an unspent pending request" unless build.status == "pending_admission" && build.receipt["attempt_consumed"] == false
      raise ArgumentError, "Image request profile is unsupported" unless PROFILE.all? { |key, value| reservation.public_send(key) == value }
      manifest = ReviewDependencyImages::Manifest.new(build.manifest)
      unless manifest.key == build.dependency_key && reservation.source_identity == build.dependency_key &&
          build.user_id == reservation.user_id && build.container_host == reservation.container_host &&
          manifest.data.fetch("recipe") == ReviewDependencyImages::Build.recipe_digest
        raise ArgumentError, "Image source identity changed"
      end
      raise ArgumentError, "Image backend is unsupported" unless backend.is_a?(Containers::Backends::LocalDocker)

      ReviewDependencyImages::Prepare.ensure_controls!(project: reservation.project, backend: backend)
      ReviewDependencyImages::Prepare.validate_execution_limits!(backend: backend)
    rescue ReviewDependencyImages::Prepare::DeferredError
      raise
    rescue ArgumentError, KeyError, TypeError => error
      raise UnavailableRequest, error.message
    end
  end
end
