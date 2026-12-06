# frozen_string_literal: true

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-064 CONTAINER-RUNTIME-069
  class Prepare
    class DeferredError < ArgumentError; end

    def self.call(project:, user:, revision:, backend: Containers.backend, input_client: nil)
      raise Pundit::NotAuthorizedError unless ProjectPolicy.new(user, project).update?
      raise ArgumentError, "Prepared review dependency preparation is disabled" unless FeatureFlags.enabled?(:prepared_review_dependency_builds, project: project)
      raise ArgumentError, "Only the local Docker backend is supported" unless backend.is_a?(Containers::Backends::LocalDocker)

      raise ArgumentError, "Prepared dependency pilot is development-only" if Rails.env.production?

      ensure_controls!(project: project, backend: backend)
      base = backend.get_image(Containers::ImageResolver::BASE_IMAGE)
      manifest = Manifest.new(
        "version" => 1, "project_id" => project.id, "repository" => project.full_name,
        "inputs" => ReadInputs.call(project: project, revision: revision, client: input_client || project.client), "base_image" => base.id,
        "ruby_version" => "3.4.13", "ruby_abi" => "3.4.0",
        "platform" => (base.info.fetch("Architecture") == "arm64" ? "aarch64-linux" : "x86_64-linux"),
        "architecture" => base.info.fetch("Architecture"), "recipe" => Build.recipe_digest
      )
      raise ArgumentError, "Unsupported pilot architecture" unless %w[arm64 amd64].include?(base.info.fetch("Architecture"))
      result = nil
      ReviewDependencyBuild.transaction do
        ReviewDependencyBuild.connection.execute("SELECT pg_advisory_xact_lock(1357180006, 0)")
        existing = ReviewDependencyBuild.find_by(project: project, dependency_key: manifest.key)
        centrally_managed = FeatureFlags.enabled?(:central_execution_admission, project: project) ||
          ExecutionReservation.where(project: project, kind: "review_dependency_image").exists?
        if centrally_managed
          return RequestBuild.call(project: project, user: user, revision: revision,
            backend: backend, manifest: manifest, existing: existing)
        end
        return existing if existing && existing.status != "deferred"

        raise ArgumentError, "Another dependency preparation is active" if ReviewDependencyBuild.active_count.positive?
        # Serialize reservation with ordinary queue starts, without blocking an operator request.
        unless ReviewDependencyBuild.connection.exec_query("SELECT pg_try_advisory_xact_lock(#{ProcessRunQueueJob::ADVISORY_LOCK_KEY})").rows.dig(0, 0)
          raise DeferredError, "Build deferred: queue admission is busy"
        end
        ensure_capacity!(project: project, user: user, backend: backend)
        result = existing || ReviewDependencyBuild.new(account: project.account, project: project, user: user,
          dependency_key: manifest.key, source_revision: revision, base_image: base.id,
          container_host: backend.identifier, manifest: manifest.data, receipt: { "limits" => ReviewDependencyBuild::LIMITS })
        result.update!(status: "queued", user: user, started_at: nil, completed_at: nil,
          receipt: result.receipt.except("failure", "error_class", "error_message", "cleanup_verified").merge("queued_at" => Time.current.utc.iso8601(6), "attempt_consumed" => false))
        Accounts::RecordActivity.call(account: project.account, actor: user, subject: result, action: "review_dependencies.prepared", metadata: { dependency_key: manifest.key })
        Rails.cache.delete(Capacity::DockerSnapshot.cache_key(backend.identifier))
      end
      begin
        raise ActiveJob::EnqueueError, "Dependency build was not enqueued" unless BuildReviewDependencyImageJob.perform_later(result.id)
      rescue StandardError => error
        result.with_lock do
          if result.status == "queued"
            message = AgentRun::ErrorMessageSanitizer.call(text: error.message)
            result.update!(status: "deferred", completed_at: Time.current,
              receipt: result.receipt.merge("attempt_consumed" => false, "cleanup_verified" => true,
                "failure" => "enqueue_failed", "error_class" => error.class.name, "error_message" => message,
                "deferrals" => (Array(result.receipt["deferrals"]) + [ { "at" => Time.current.utc.iso8601, "reason" => message } ]).last(10)))
          end
        end
        raise
      end
      result.reload
    end

    def self.ensure_capacity!(project:, user:, backend:, already_admitted: false, execution_reservation: nil)
      ensure_controls!(project: project, backend: backend)
      validate_execution_limits!(backend: backend)
      if already_admitted
        return ensure_scheduled_headroom!(project: project, user: user, backend: backend,
          reservation: execution_reservation) if execution_reservation

        return ensure_reserved_headroom!(backend: backend)
      end

      snapshot = Capacity::DockerSnapshot.call(backend: backend, force_refresh: true)
      raise ArgumentError, "Billed backends are outside this pilot" if Capacity::InfrastructureLimits.rate_cents_per_hour(host: backend.identifier).positive?
      decision = Capacity::RunAdmission.call(user: user, project: project, docker_snapshot: snapshot.to_run_admission_h, selected_host: backend.identifier,
        requested_resources: { cpu_quota: 100_000, memory_bytes: ReviewDependencyBuild::MEMORY_BYTES, disk_bytes: 3.gigabytes },
        execution_reservation: execution_reservation)
      raise DeferredError, "Build deferred: #{decision[:reason]}" unless decision[:allowed]
      raise DeferredError, "Build deferred: physical backing storage is unavailable" unless snapshot.backing_storage_available?
      raise DeferredError, "Build deferred: backing storage reserve" unless snapshot.backing_storage_available_bytes >= 8.gigabytes
      raise DeferredError, "Build deferred: stale or degraded capacity sample" unless snapshot.fresh? && !snapshot.degraded?
      required = ReviewDependencyBuild::MEMORY_BYTES + 256.megabytes
      raise DeferredError, "Build deferred: memory headroom (#{snapshot.available_memory_bytes} available, #{required} required after reservations)" unless snapshot.available_memory_bytes >= required

      decision
    end

    def self.ensure_scheduled_headroom!(project:, user:, backend:, reservation:)
      reservation.reload
      unless reservation.kind == "review_dependency_image" && %w[admitted running].include?(reservation.state) &&
          reservation.project_id == project.id && reservation.account_id == project.account_id &&
          reservation.user_id == user.id && reservation.container_host == backend.identifier &&
          reservation.review_dependency_build&.status.in?(%w[queued running])
        raise ArgumentError, "A current image admission is required"
      end
      raise ArgumentError, "Billed backends are outside this pilot" if Capacity::InfrastructureLimits.rate_cents_per_hour(host: backend.identifier).positive?

      snapshot = Capacity::DockerSnapshot.call(backend: backend, force_refresh: true)
      unless snapshot.fresh? && !snapshot.degraded?
        raise DeferredError, "Build deferred: stale or degraded capacity sample"
      end
      unless snapshot.backing_storage_available? && snapshot.backing_storage_available_bytes >= 8.gigabytes
        raise DeferredError, "Build deferred: physical backing storage reserve unavailable"
      end
      observed = snapshot.to_run_admission_h.fetch(:agent_memory_bytes).to_i
      growth = [ Capacity::AgentMemoryReservation.call(host: backend.identifier) - observed, 0 ].max
      promised = Capacity::ExecutionPromises.capture.requested_resources(container_host: backend.all_host_identifiers)[:memory_bytes]
      required = growth + promised + 256.megabytes
      if snapshot.available_memory_bytes < required
        raise DeferredError, "Build deferred: authoritative remaining memory headroom unavailable"
      end
    end
    # The queued build already owns capacity. Recheck authoritative physical
    # headroom without treating it as a second candidate allocation.
    def self.ensure_reserved_headroom!(backend:)
      raise ArgumentError, "Billed backends are outside this pilot" if Capacity::InfrastructureLimits.rate_cents_per_hour(host: backend.identifier).positive?
      observation = backend.backing_storage_observation
      unless observation[:scope] && observation[:available_bytes].is_a?(Numeric) && observation[:available_bytes] >= 8.gigabytes && observation[:observed_at] && observation[:observed_at] >= 30.seconds.ago
        raise DeferredError, "Build deferred: physical backing storage reserve unavailable"
      end
      info = backend.system_info
      available = info["PaidHostMemAvailable"]
      agents = TenantContext.with_system_access do
        Capacity::RequestedResources.sum_for(AgentRun.capacity_inflight_for_host(backend.identifier))[:memory_bytes]
      end
      required = agents + ReviewDependencyBuild.reserved_memory_for(backend.identifier) + 256.megabytes
      raise DeferredError, "Build deferred: authoritative memory headroom unavailable" unless available.is_a?(Numeric) && available >= required
    end
    def self.validate_execution_limits!(backend:)
      limits = Capacity::InfrastructureLimits.current(host: backend.identifier)
      { cpu_quota: 100_000, memory_bytes: ReviewDependencyBuild::MEMORY_BYTES, disk_bytes: 3.gigabytes }.each do |resource, amount|
        ceiling = limits[:"max_execution_#{resource}_limit"].to_i
        raise DeferredError, "Build deferred: #{resource} ceiling" if ceiling.positive? && amount > ceiling
      end
    end

    def self.ensure_controls!(project:, backend:)
      stopped = TenantContext.with_system_access do
        controls = ExecutionControl.enabled
        controls.where(scope: "global").or(controls.where(scope: "account", account_id: project.account_id))
          .or(controls.where(scope: "project", project_id: project.id)).exists? ||
          DockerHost.disabled_placement_identifiers(project.account_id).include?(backend.identifier)
      end
      raise DeferredError, "Build deferred: execution control enabled" if stopped
    end
  end
end
