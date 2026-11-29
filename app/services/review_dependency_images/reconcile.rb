# frozen_string_literal: true

module ReviewDependencyImages
  # Cleanup only: this operation cannot renew or execute a build attempt.
  # @spec CONTAINER-RUNTIME-064 CONTAINER-RUNTIME-065
  class Reconcile
    def self.call(build:, user:, backend: Containers.backend)
      raise Pundit::NotAuthorizedError unless ProjectPolicy.new(user, build.project).update?
      raise ArgumentError, "Build backend changed" unless backend.is_a?(Containers::Backends::LocalDocker) && backend.identifier == build.container_host

      build.with_lock do
        deferred = build.status == "deferred"
        return build if deferred && build.receipt["cleanup_verified"] == true

        queued_at = build.receipt["queued_at"] ? Time.iso8601(build.receipt["queued_at"]) : build.created_at
        timeout = Integer(build.receipt.dig("limits", "timeout_seconds"), exception: false)
        timeout = ReviewDependencyBuild::TIMEOUT_SECONDS unless timeout&.positive?
        cutoff = timeout.seconds.ago
        raise ArgumentError, "Preparation is still within its deadline" if (build.status == "queued" && queued_at > cutoff) || (build.status == "running" && build.started_at && build.started_at > cutoff)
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
        receipt["failure"] = "exhausted_attempt_reconciled" unless deferred
        build.update!(status: deferred ? "deferred" : "failed", completed_at: build.completed_at || Time.current, receipt: receipt)
        build
      end
    end
  end
end
