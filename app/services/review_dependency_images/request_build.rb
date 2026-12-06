# frozen_string_literal: true

module ReviewDependencyImages
  # Called inside Prepare's manifest identity lock. Requests hold no capacity.
  # @spec EXECUTION-ADMISSION-001 EXECUTION-ADMISSION-003
  class RequestBuild
    def self.call(project:, user:, revision:, backend:, manifest:, existing:)
      if existing
        reservation = existing.execution_reservations.order(generation: :desc).first
        return existing if reservation || existing.status != "deferred"
        raise ArgumentError, "Consumed dependency attempts cannot be renewed" if existing.receipt["attempt_consumed"] == true
      end

      now = Time.current
      build = existing || ReviewDependencyBuild.new(account: project.account, project: project,
        user: user, dependency_key: manifest.key, source_revision: revision,
        base_image: manifest.data.fetch("base_image"), container_host: backend.identifier,
        manifest: manifest.data, receipt: { "limits" => ReviewDependencyBuild::LIMITS })
      build.update!(status: "pending_admission", user: user,
        receipt: build.receipt.merge("attempt_consumed" => false, "requested_at" => now.utc.iso8601(6)))
      build.execution_reservations.create!(account: project.account, project: project, user: user,
        kind: "review_dependency_image", capacity_class: "background",
        profile_name: "review_dependency_image", profile_version: 1, generation: 1,
        priority: AgentRun::QUEUE_PRIORITIES.fetch(:manual).fetch(:indicator) - 1,
        container_host: backend.identifier, source_identity: manifest.key,
        idempotency_key: "review_dependency_image:#{build.id}:1",
        cpu_quota: ReviewDependencyBuild::LIMITS.fetch("cpu_quota"),
        memory_bytes: ReviewDependencyBuild::MEMORY_BYTES, disk_bytes: 3.gigabytes,
        concurrency_units: 1, pids_limit: ReviewDependencyBuild::LIMITS.fetch("pids"),
        execution_timeout_seconds: ReviewDependencyBuild::TIMEOUT_SECONDS,
        requested_at: now, request_expires_at: now + 1.hour)
      Accounts::RecordActivity.call(account: project.account, actor: user, subject: build,
        action: "review_dependencies.requested", metadata: { dependency_key: manifest.key })
      build
    end
  end
end
