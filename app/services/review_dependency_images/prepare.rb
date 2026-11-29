# frozen_string_literal: true

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-056 CONTAINER-RUNTIME-061
  class Prepare
    class DeferredError < ArgumentError; end

    def self.call(project:, user:, revision:, backend: Containers.backend, input_client: nil)
      raise Pundit::NotAuthorizedError unless ProjectPolicy.new(user, project).update?
      raise ArgumentError, "Prepared review dependency pilot is disabled" unless FeatureFlags.enabled?(:prepared_review_dependencies, project: project)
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
        return existing if existing && existing.status != "deferred"

        raise ArgumentError, "Another dependency preparation is active" if ReviewDependencyBuild.active_count.positive?
        ensure_capacity!(project: project, user: user, backend: backend)
        result = existing || ReviewDependencyBuild.new(account: project.account, project: project, user: user,
          dependency_key: manifest.key, source_revision: revision, base_image: base.id,
          container_host: backend.identifier, manifest: manifest.data, receipt: { "limits" => ReviewDependencyBuild::LIMITS })
        result.update!(status: "queued", user: user, started_at: nil, completed_at: nil)
        Accounts::RecordActivity.call(account: project.account, actor: user, subject: result, action: "review_dependencies.prepared", metadata: { dependency_key: manifest.key })
        Rails.cache.delete(Capacity::DockerSnapshot.cache_key(backend.identifier))
      end
      BuildReviewDependencyImageJob.perform_later(result.id)
      result
    end

    def self.ensure_capacity!(project:, user:, backend:, already_admitted: false)
      ensure_controls!(project: project, backend: backend)
      validate_execution_limits!(backend: backend)
      return ensure_reserved_headroom!(backend: backend) if already_admitted

      snapshot = Capacity::DockerSnapshot.call(backend: backend, force_refresh: true)
      raise ArgumentError, "Billed backends are outside this pilot" if Capacity::InfrastructureLimits.rate_cents_per_hour(host: backend.identifier).positive?
      decision = Capacity::RunAdmission.call(user: user, project: project, docker_snapshot: snapshot.to_run_admission_h, selected_host: backend.identifier,
        requested_resources: { cpu_quota: 100_000, memory_bytes: ReviewDependencyBuild::MEMORY_BYTES, disk_bytes: 3.gigabytes })
      raise DeferredError, "Build deferred: #{decision[:reason]}" unless decision[:allowed]
      raise DeferredError, "Build deferred: physical backing storage is unavailable" unless snapshot.backing_storage_available?
      raise DeferredError, "Build deferred: backing storage reserve" unless snapshot.backing_storage_available_bytes >= 8.gigabytes
      raise DeferredError, "Build deferred: stale or degraded capacity sample" unless snapshot.fresh? && !snapshot.degraded?
      required = ReviewDependencyBuild::MEMORY_BYTES + 256.megabytes
      raise DeferredError, "Build deferred: memory headroom (#{snapshot.available_memory_bytes} available, #{required} required after reservations)" unless snapshot.available_memory_bytes >= required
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
