# frozen_string_literal: true

module ReviewDependencyImages
  # Reconciliation never renews or executes a build attempt.
  # @spec CONTAINER-RUNTIME-064 CONTAINER-RUNTIME-065 CONTAINER-RUNTIME-076 CONTAINER-RUNTIME-079
  class Reconcile
    def self.call(build:, user:, backend: Containers.backend, local_image_id: nil)
      raise Pundit::NotAuthorizedError unless ProjectPolicy.new(user, build.project).update?
      raise ArgumentError, "Build backend changed" unless backend.is_a?(Containers::Backends::LocalDocker) && backend.identifier == build.container_host

      reconcile_reservation(build: build, user: user, backend: backend, local_image_id: local_image_id)
    end

    # Internal cleanup can outlive the request actor; it cannot recover an image or execute work.
    def self.reconcile_execution(build:, backend:)
      raise ArgumentError, "Build backend changed" unless backend.is_a?(Containers::Backends::LocalDocker) && backend.identifier == build.container_host

      reservation = build.current_execution_reservation
      raise ArgumentError, "Scheduler-owned cleanup required" unless reservation

      reservation.with_lock do
        unless execution_cleanup_ready?(reservation: reservation, build: build)
          raise ArgumentError, "Image execution is not ready for cleanup"
        end
        reconcile_reservation(build: build, user: nil, backend: backend, local_image_id: nil)
      end
    end

    def self.execution_cleanup_ready?(reservation:, build:, now: Time.current)
      return false unless %w[running cleanup_pending].include?(reservation.state)
      return true if reservation.execution_deadline_at && reservation.execution_deadline_at <= now
      return false unless reservation.state == "cleanup_pending"

      known_creation = build.container_id.present? || build.receipt["container_name"].blank?
      finished = build.status == "failed" && build.completed_at.present?
      known_creation && (finished || reservation.defer_reason == "operator_cancelled")
    end

    def self.reconcile_reservation(build:, user:, backend:, local_image_id:)
      reservation = build.current_execution_reservation
      return reconcile_owned(build: build, user: user, backend: backend, local_image_id: local_image_id) unless reservation

      reservation.with_lock do
        result = reconcile_owned(build: build, user: user, backend: backend,
          local_image_id: local_image_id, reservation: reservation)
        if result.receipt["cleanup_verified"] == true && !reservation.terminal?
          now = Time.current
          state = if reservation.defer_reason == "operator_cancelled"
            "cancelled"
          else
            reservation.started_at.present? || reservation.state == "cleanup_pending" ? "released" : "cancelled"
          end
          reservation.update!(state: state, completed_at: now, cleanup_verified_at: now)
        end
        result
      end
    end

    private_class_method :reconcile_reservation

    def self.reconcile_owned(build:, user:, backend:, local_image_id:, reservation: nil)
      build.with_lock do
        if reservation && build.current_execution_reservation&.id != reservation.id
          raise ArgumentError, "Image cleanup ownership changed"
        end
        raise ArgumentError, "Pending dependency requests are managed by the scheduler" if build.status == "pending_admission"

        return recover_artifact!(build, user, backend, local_image_id) if local_image_id

        deferred = build.status == "deferred"
        return build if deferred && build.receipt["cleanup_verified"] == true

        queued_at = build.receipt["queued_at"] ? Time.iso8601(build.receipt["queued_at"]) : build.created_at
        timeout = Integer(build.receipt.dig("limits", "timeout_seconds"), exception: false)
        timeout = ReviewDependencyBuild::TIMEOUT_SECONDS unless timeout&.positive?
        cutoff = timeout.seconds.ago
        cancelled = reservation&.state == "cleanup_pending" && reservation.defer_reason == "operator_cancelled"
        known_creation = build.container_id.present? || build.receipt["container_name"].blank?
        within_deadline = (build.status == "queued" && queued_at > cutoff) || (build.status == "running" && build.started_at && build.started_at > cutoff)
        raise ArgumentError, "Preparation is still within its deadline" if within_deadline && !(cancelled && known_creation)
        return build if build.status == "succeeded" || (build.status == "failed" && build.receipt["cleanup_verified"] == true)

        identifier = build.container_id.presence || build.receipt["container_name"].presence
        if identifier
          begin
            container = backend.get_container(identifier)
            raise ArgumentError, "Owned build label mismatch" unless container.info.dig("Config", "Labels", "dev.paid.review-dependency-build") == build.id.to_s && build.receipt["ownership_token"].present? && container.info.dig("Config", "Labels", "dev.paid.review-dependency-owner") == build.receipt["ownership_token"]

            backend.delete_container(container, force: true, deadline: 10)
            backend.get_container(identifier)
            raise ArgumentError, "Owned build cleanup is not verified"
          rescue Docker::Error::NotFoundError
            # The daemon independently confirms the owned resource is absent.
          end
        end
        receipt = build.receipt.merge("cleanup_verified" => true, "reconciled_at" => Time.current.utc.iso8601)
        receipt["failure"] = cancelled ? "operator_cancelled" : "exhausted_attempt_reconciled" unless deferred
        build.update!(status: deferred ? "deferred" : "failed", completed_at: build.completed_at || Time.current, receipt: receipt)
        build
      end
    end
    private_class_method :reconcile_owned

    def self.recover_artifact!(build, user, backend, image_id)
      raise ArgumentError, "Prepared dependency pilot is development-only" if Rails.env.production?
      raise ArgumentError, "Prepared review dependency preparation is disabled" unless FeatureFlags.enabled?(:prepared_review_dependency_builds, project: build.project)
      raise ArgumentError, "Immutable artifact digest required" unless image_id.is_a?(String) && image_id.match?(/\Asha256:[0-9a-f]{64}\z/)
      return build if build.status == "succeeded" && build.receipt.dig("artifact_recovery", "image_id") == image_id

      response_failed_at = verify_attempt!(build, image_id)
      ensure_container_absent!(backend, build.container_id)
      image = backend.get_image(image_id)
      verify_base!(backend, build, image)
      created_at = verified_artifact_time(build, image, image_id, response_failed_at)
      original = build.receipt.deep_dup
      recovery = { "original_status" => build.status, "original_receipt" => original,
        "original_completed_at" => build.completed_at.utc.iso8601(6), "actor_id" => user.id,
        "recovered_at" => Time.current.utc.iso8601(6), "image_id" => image_id,
        "kind" => original["local_image_id"].present? ? "committed_cleanup" : "lost_commit_response",
        "image_created_at" => created_at.utc.iso8601(9) }
      receipt = original.except("failure", "error_class", "error_message").merge(
        "local_image_id" => image_id, "build_exit_code" => 0, "cleanup_verified" => true, "artifact_recovery" => recovery)
      build.update!(status: "succeeded", completed_at: created_at, receipt: receipt)
      Accounts::RecordActivity.call(account: build.account, actor: user, subject: build,
        action: "review_dependencies.artifact_recovered", metadata: { build_id: build.id, image_id: image_id, source_revision: build.source_revision, original_status: "failed" })
      build
    end
    private_class_method :recover_artifact!

    def self.verify_attempt!(build, image_id)
      receipt = build.receipt
      unless build.status == "failed" && build.started_at && build.completed_at && build.container_id.present? &&
          receipt["attempt_consumed"] == true && (receipt["cleanup_verified"] == true || receipt["local_image_id"].present?)
        raise ArgumentError, "Cleaned-up consumed failed attempt required"
      end
      unless receipt["failure"] == "preparation_failed" && receipt["error_class"] == "Docker::Error::TimeoutError"
        raise ArgumentError, "Original Docker commit timeout required"
      end
      response_failed_at = receipt["local_image_id"].present? ? recorded_commit_time(build, image_id) : response_failure_time(receipt)
      raise ArgumentError, "Original execution limits differ" unless receipt["limits"] == ReviewDependencyBuild::LIMITS
      unless response_failed_at >= build.started_at && response_failed_at <= build.started_at + receipt.fetch("limits").fetch("timeout_seconds")
        raise ArgumentError, "Original commit response failure time is outside the attempt"
      end
      phases = receipt["phases"]
      unless phases.is_a?(Array) && phases.all? { |phase| complete_phase?(phase) } &&
          phases.map { |phase| phase["phase"] } == %w[native_tools network_isolation dependencies]
        raise ArgumentError, "Complete successful native phases required"
      end
      manifest = Manifest.new(build.manifest)
      unless manifest.key == build.dependency_key && manifest.data.values_at("project_id", "repository", "base_image") ==
          [ build.project_id, build.project.full_name, build.base_image ] && receipt["ownership_token"].to_s.match?(/\A[0-9a-f]{32}\z/)
        raise ArgumentError, "Original artifact provenance differs"
      end
      response_failed_at
    end
    private_class_method :verify_attempt!

    def self.complete_phase?(phase)
      phase.is_a?(Hash) && phase["exit_code"] == 0 && phase["output_complete"] == true &&
        phase["output_sha256"].is_a?(String) && phase["output_sha256"].match?(Manifest::HEX) &&
        phase["output_bytes"].is_a?(Integer) && phase["output_bytes"].between?(0, Build::MAX_OUTPUT_BYTES)
    end
    private_class_method :complete_phase?

    def self.recorded_commit_time(build, image_id)
      receipt = build.receipt
      unless receipt["local_image_id"] == image_id && receipt["build_exit_code"] == 0 &&
          receipt["cleanup_error_class"] == receipt["error_class"] &&
          receipt.values_at("monitor_error_class", "monitor_cleanup_error_class").all?(&:blank?)
        raise ArgumentError, "Successful recorded commit with cleanup timeout required"
      end
      build.started_at
    end
    private_class_method :recorded_commit_time

    def self.response_failure_time(receipt)
      Time.iso8601(receipt.fetch("response_failed_at"))
    rescue KeyError, ArgumentError, TypeError
      raise ArgumentError, "Original commit response failure time required"
    end
    private_class_method :response_failure_time

    def self.ensure_container_absent!(backend, container_id)
      backend.get_container(container_id, deadline: 5)
      raise ArgumentError, "Owned container is still present"
    rescue Docker::Error::NotFoundError
      # Independent daemon evidence; no deletion or execution during recovery.
    end
    private_class_method :ensure_container_absent!

    def self.verify_base!(backend, build, image)
      base = backend.get_image(build.base_image)
      layers = image.info.dig("RootFS", "Layers")
      base_layers = base.info.dig("RootFS", "Layers")
      unless base.id == build.base_image && base.info["Architecture"] == build.manifest.fetch("architecture") &&
          base_layers.is_a?(Array) && base_layers.any? && layers.is_a?(Array) &&
          layers.size > base_layers.size && layers.first(base_layers.size) == base_layers &&
          image.info.dig("Config", "Entrypoint") == base.info.dig("Config", "Entrypoint")
        raise ArgumentError, "Artifact base layers or entrypoint differ"
      end
    end
    private_class_method :verify_base!

    def self.verified_artifact_time(build, image, image_id, response_failed_at)
      info = image.info
      expected_labels = { "dev.paid.review-dependency-build" => build.id.to_s,
        "dev.paid.review-dependency-owner" => build.receipt.fetch("ownership_token") }
      config = info.fetch("Config", {})
      unless image.id == image_id && info["Parent"] == build.base_image && info["Architecture"] == build.manifest.fetch("architecture") &&
          config.values_at("User", "WorkingDir", "Cmd") == [ "agent", "/workspace", [ "/bin/bash" ] ] &&
          expected_labels.all? { |key, value| config.fetch("Labels", {})[key] == value }
        raise ArgumentError, "Artifact identity or ownership differs"
      end
      created_at = Time.iso8601(info["Created"].to_s)
      unless created_at > response_failed_at && created_at >= build.started_at &&
          created_at <= build.started_at + build.receipt.fetch("limits").fetch("timeout_seconds") && created_at <= Time.current &&
          (build.receipt["local_image_id"].blank? || created_at <= build.completed_at)
        raise ArgumentError, "Artifact creation is outside the original attempt"
      end
      created_at
    end
    private_class_method :verified_artifact_time
  end
end
