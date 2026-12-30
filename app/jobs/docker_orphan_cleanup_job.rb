# frozen_string_literal: true

# Removes orphaned Docker containers and volumes that are no longer in use.
#
# Resources become orphaned when:
# - A Temporal workflow crashes without executing its ensure block
# - Container cleanup fails or is skipped
# - A worker process crashes mid-execution
#
# Cleans up in order: agent containers, service containers, then volumes.
# Order matters because volumes can't be removed while containers reference them.
#
# Scheduled via GoodJob cron every 5 minutes.
class DockerOrphanCleanupJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

queue_as :within_5_minutes

  good_job_control_concurrency_with(
    total_limit: 1,
    enqueue_limit: 1,
    key: "docker_orphan_cleanup"
  )

  VOLUME_PREFIX = "paid-workspace-"
  POOL_VOLUME_PREFIX = "paid-pool-workspace-"
  COLLECTOR_VOLUME_PREFIX = "paid-collector-"
  COLLECTOR_CONTAINER_LABEL = "paid.resource=collector_container"
  COLLECTOR_STALE_AFTER = 1.hour
  STANDALONE_TEXT_CONTAINER_LABEL = "paid.resource=standalone_text_container"
  STANDALONE_TEXT_STALE_AFTER = 5.minutes

  def perform
    agent_removed = 0
    pool_removed = 0
    collector_removed = 0
    standalone_text_removed = 0
    service_removed = 0
    volume_result = { found: 0, removed: 0, failed: 0, active: 0, retained: 0 }

    Containers.all_backends.each do |backend|
      agent_removed += cleanup_agent_containers(backend: backend)
      pool_removed += cleanup_pool_containers(backend: backend)
      collector_removed += cleanup_collector_containers(backend: backend)
      standalone_text_removed += cleanup_standalone_text_containers(backend: backend)
      service_removed += cleanup_service_containers(backend: backend)
      cleanup_preview_tunnel_reservations(backend: backend)
      backend_volume_result = cleanup_volumes(backend: backend)
      volume_result = volume_result.merge(backend_volume_result) { |_key, old_val, new_val| old_val + new_val }
    end

    Rails.logger.info(
      message: "container_manager.orphan_cleanup_complete",
      agent_containers_removed: agent_removed,
      pool_containers_removed: pool_removed,
      collector_containers_removed: collector_removed,
      standalone_text_containers_removed: standalone_text_removed,
      service_containers_removed: service_removed,
      volumes_found: volume_result[:found],
      volumes_removed: volume_result[:removed],
      volumes_failed: volume_result[:failed],
      volumes_active: volume_result[:active],
      volumes_retained: volume_result[:retained]
    )
  end

  private

  # Phase 1: Remove agent containers whose runs are no longer active.
  # Skips containers for runs with an unexpired retention TTL.
  # @spec CONTAINER-RUNTIME-003
  def cleanup_agent_containers(backend:)
    containers = list_containers_by_label("paid.agent_run_id", backend: backend)
    return 0 if containers.empty?

    agent_run_ids = containers.filter_map { |c| c.info.dig("Labels", "paid.agent_run_id") }
    numeric_ids = agent_run_ids.select { |id| id.match?(/\A\d+\z/) }
    # Docker exposes the run label before provisioning persists container_host.
    active_ids = AgentRun.capacity_inflight_for_host(backend.identifier)
      .where(id: numeric_ids)
      .pluck(:id)
      .map(&:to_s)
      .to_set
    retained_ids = agent_runs_for_backend(backend, AgentRun.all)
      .where(id: numeric_ids)
      .where("container_retained_until > ?", Time.current)
      .where("COALESCE(external_metadata->'failed_workspace_retention'->>'workspace_only', 'false') != 'true'")
      .pluck(:id)
      .map(&:to_s)
      .to_set

    removed = 0
    containers.each do |container|
      run_id = container.info.dig("Labels", "paid.agent_run_id")
      next if active_ids.include?(run_id)
      next if retained_ids.include?(run_id)

      Rails.logger.info(
        message: "container_manager.orphaned_agent_container_removal",
        agent_run_id: run_id,
        backend: backend.identifier,
        container_id: container.id,
        reason: "no_active_or_retained_owner_on_backend"
      )
      removed += 1 if stop_and_remove_container(container, "agent", run_id, backend: backend)
    end
    removed
  end

  # Phase 2: Remove stale warm-pool containers no longer tracked in the DB.
  def cleanup_pool_containers(backend:)
    containers = list_containers_by_label("paid.container_pool=true", backend: backend)
    return 0 if containers.empty?

    removed = 0
    containers.each do |container|
      entry_id = container.info.dig("Labels", "paid.container_pool_entry_id")
      entry = pool_entries_for_backend(backend).find_by(id: entry_id) if entry_id.present?
      if entry&.status.in?(%w[warm warming claimed]) && pool_entry_active?(entry)
        next unless entry.status == "claimed" && entry.agent_run&.workspace_only_retention?
      end

      if entry&.status == "claimed" && entry.agent_run
        removed += 1 if cleanup_owned_pool_container(container, entry, backend:)
      else
        removed += 1 if stop_and_remove_container(container, "pool", entry_id, backend: backend)
        entry&.destroy!
      end
    end
    removed
  end

  def cleanup_owned_pool_container(container, entry, backend:)
    owner = entry.agent_run
    owner.with_lock do
      return false if owner.status.in?(AgentRun::DEDUP_BLOCKING_STATUSES)
      return false if owner.container_retained? && !owner.workspace_only_retention?

      Containers::RetainFailedWorkspace.before_workspace_cleanup(agent_run: owner, volume_name: entry.workspace_volume, backend:)
      removed = stop_and_remove_container(container, "pool", entry.id, backend:)
      entry.destroy! unless owner.container_retained?
      removed
    end
  end

  # Phase 3: remove collectors whose exact persisted ownership lease expired
  # after its worker disappeared, and stale stopped collectors with no owner.
  def cleanup_collector_containers(backend:)
    containers = list_containers_by_label(COLLECTOR_CONTAINER_LABEL, backend: backend)
    return 0 if containers.empty?

    removed = 0
    containers.each do |container|
      project_id = container.info.dig("Labels", "paid.project_id")
      removed += 1 if cleanup_abandoned_collector_container(container, project_id:, backend: backend)
    end
    removed
  end

  # Remove disposable text containers whose worker died before its ensure ran.
  def cleanup_standalone_text_containers(backend:)
    containers = list_containers_by_label(STANDALONE_TEXT_CONTAINER_LABEL, backend: backend)
    containers.count do |container|
      next false unless standalone_text_container_stale?(container)

      account_id = container.info.dig("Labels", "paid.account_id")
      stop_and_remove_container(container, "standalone_text", account_id, backend: backend)
    end
  end

  def standalone_text_container_stale?(container)
    expires_at = container.info.dig("Labels", "paid.expires_at")
    deadline = expires_at.present? ? Time.zone.parse(expires_at) : container_created_at(container) + STANDALONE_TEXT_STALE_AFTER
    deadline < Time.current
  rescue ArgumentError
    true
  end

  # Phase 4: Remove service containers with zero in-flight capacity runs.
  def cleanup_service_containers(backend:)
    containers = list_containers_by_label("paid.service_container=true", backend: backend)
    return 0 if containers.empty?

    removed = 0
    containers.each do |container|
      sc_id = container.info.dig("Labels", "paid.service_container_id")
      service_container = ServiceContainer.find_by(id: sc_id) if sc_id.present?

      stale_on_backend = service_container&.docker_container_id.present? &&
        service_container.docker_container_id != container.id
      orphaned = service_container.nil? || stale_on_backend ||
        service_container.capacity_inflight_agent_run_count == 0

      if orphaned && stop_and_remove_container(container, "service", sc_id, backend: backend)
        unless stale_on_backend
          begin
            service_container&.update!(status: "stopped", docker_container_id: nil)
          rescue ActiveRecord::ActiveRecordError => e
            Rails.logger.warn(
              message: "container_manager.service_container_db_update_failed",
              service_container_id: sc_id,
              error_class: e.class.name,
              error: e.message
            )
          end
        end
        removed += 1
      end
    end
    removed
  end

  # Phase 5: Remove orphaned workspace volumes.
  # Skips volumes for runs with an unexpired retention TTL.
  # @spec CONTAINER-RUNTIME-091
  def cleanup_volumes(backend:)
    volumes = list_all_managed_volumes(backend: backend)
    return { found: 0, removed: 0, failed: 0, active: 0, retained: 0 } if volumes.empty?

    removed = 0
    failed = 0
    active = 0
    retained = 0
    active_pool_volume_names = active_pool_volume_names_for_backend(backend)
    active_collector_volume_names = active_collector_volume_names_for_backend(backend)
    volumes.each do |volume|
      if volume.id.start_with?(COLLECTOR_VOLUME_PREFIX)
        if active_collector_volume_names.include?(volume.id)
          active += 1
          next
        end

        unless collector_volume_stale?(volume)
          active += 1
          next
        end

        if remove_volume(volume, nil, backend: backend)
          removed += 1
        else
          failed += 1
        end
        next
      end

      if volume.id.start_with?(POOL_VOLUME_PREFIX)
        if active_pool_volume_names.include?(volume.id)
          active += 1
          next
        end

        if remove_volume(volume, nil, backend: backend)
          removed += 1
        else
          failed += 1
        end
        next
      end

      case cleanup_agent_workspace(volume, backend: backend)
      when :active then active += 1
      when :retained then retained += 1
      when :removed then removed += 1
      when :failed then failed += 1
      end
    end
    { found: volumes.size, removed: removed, failed: failed, active: active, retained: retained }
  end

  def cleanup_agent_workspace(volume, backend:)
    run_id = volume.id.delete_prefix(VOLUME_PREFIX)
    run = AgentRun.find_by(id: run_id)
    return remove_volume(volume, run_id, backend: backend) ? :removed : :failed unless run

    # Keep the owner locked through deletion so a resume cannot race the check.
    run.with_lock do
      host = run.workspace_volume_host
      owns_workspace = host.blank? || backend.all_host_identifiers.include?(host) || backend.owns_host?(host)
      if owns_workspace
        return :active if run.status.in?(AgentRun::DEDUP_BLOCKING_STATUSES)
        Containers::RetainFailedWorkspace.before_workspace_cleanup(agent_run: run, volume_name: volume.id, backend:) unless run.container_retained?
        return :retained if run.container_retained?
      end

      remove_volume(volume, run_id, backend: backend) ? :removed : :failed
    end
  end

  def cleanup_preview_tunnel_reservations(backend:)
    Previews::TunnelManager.prune_stale_reservations!(
      range: Previews::TunnelManager.port_range,
      backend: backend
    )
  rescue Previews::TunnelManager::Error, ActiveRecord::ActiveRecordError => e
    Rails.logger.warn(
      message: "preview_tunnel.reservation_cleanup_failed",
      backend: backend.identifier,
      error_class: e.class.name,
      error: e.message
    )
  end

  def list_containers_by_label(label, backend:)
    backend.list_containers(all: true, filters: { label: [ label ] }.to_json)
  rescue Docker::Error::DockerError => e
    Rails.logger.error(
      message: "container_manager.container_list_failed",
      label: label,
      backend: backend.identifier,
      error: e.message
    )
    []
  end

  def stop_and_remove_container(container, kind, resource_id, backend:)
    begin
      backend.stop_container(container, timeout: 10)
    rescue Docker::Error::NotFoundError, Docker::Error::ClientError
      # Already stopped or gone
    end
    begin
      backend.delete_container(container, force: true, v: true)
    rescue Docker::Error::NotFoundError
      # Container disappeared between stop and delete (race condition)
    end
    true
  rescue Docker::Error::DockerError => e
    Rails.logger.warn(
      message: "container_manager.orphaned_container_removal_failed",
      kind: kind,
      resource_id: resource_id,
      backend: backend.identifier,
      error: e.message
    )
    false
  end

  def list_all_managed_volumes(backend:)
    backend.list_volumes.select do |v|
      v.id.start_with?(VOLUME_PREFIX) || v.id.start_with?(POOL_VOLUME_PREFIX) || v.id.start_with?(COLLECTOR_VOLUME_PREFIX)
    end
  rescue Docker::Error::DockerError => e
    Rails.logger.error(
      message: "container_manager.volume_list_failed",
      backend: backend.identifier,
      error: e.message
    )
    []
  end

  def remove_volume(volume, agent_run_id, backend:)
    backend.delete_volume(volume)
    true
  rescue Docker::Error::NotFoundError
    true # Volume disappeared between listing and removal (race condition)
  rescue Docker::Error::DockerError => e
    Rails.logger.warn(
      message: "container_manager.orphaned_volume_removal_failed",
      volume_name: volume.id,
      agent_run_id: agent_run_id,
      backend: backend.identifier,
      error: e.message
    )
    false
  end

  def pool_entry_active?(entry)
    return true if entry.status == "warm"
    return entry.created_at >= ContainerPoolEntry::WARMING_STALE_AFTER.ago if entry.status == "warming"

    claimed_pool_entry_active?(entry)
  end

  def active_claimed_pool_entries(backend)
    pool_entries_for_backend(backend).claimed
      .joins(:agent_run)
      .where(
        AgentRun.arel_table[:status].in(AgentRun::UNFINISHED_STATUSES).or(
          AgentRun.arel_table[:container_retained_until].gt(Time.current)
        )
      )
  end

  def active_pool_volume_names_for_backend(backend)
    @active_pool_volume_names ||= {}
    @active_pool_volume_names[backend.identifier] ||= begin
      warm_names = pool_entries_for_backend(backend).warm.pluck(:workspace_volume)
      warming_names = pool_entries_for_backend(backend).active_warming.pluck(:workspace_volume)
      claimed_names = active_claimed_pool_entries(backend).pluck(:workspace_volume)

      (warm_names + warming_names + claimed_names).to_set
    end
  end

  def active_collector_volume_names_for_backend(backend)
    @active_collector_volume_names ||= {}
    @active_collector_volume_names[backend.identifier] ||= begin
      list_containers_by_label(COLLECTOR_CONTAINER_LABEL, backend: backend)
        .select { |container| collector_container_active?(container, backend:) }
        .flat_map { |container| collector_volume_names_for(container) }
        .to_set
    end
  end

  # `State` shape differs by backend: Docker's list API (local/remote) returns a
  # string ("running", "exited", ...), while the swarm backend builds a nested
  # hash ({ "Running" => true, ... }); both are tolerated. A running collector
  # is active unless its owner resolves and its matching lease has expired, so
  # an expired-lease collector's volume is not protected here. In-use volume
  # protection for that case relies on Docker refusing to remove a volume that
  # a live container still mounts.
  def collector_container_active?(container, backend:)
    return false unless collector_running?(container)

    collector_run = collector_run_for(container)
    return true unless collector_run

    lease = collector_container_lease_for(container, backend:, collector_run:)
    lease.present? && lease.expires_at > Time.current
  end

  # @spec KNOWLEDGE-019
  def cleanup_abandoned_collector_container(container, project_id:, backend:)
    collector_run = collector_run_for(container)
    return cleanup_unowned_collector_container(container, project_id:, backend:) unless collector_run

    collector_run.with_lock do
      lease = collector_container_lease_for(container, backend:, collector_run:)
      return unknown_collector_ownership!(container, backend:) unless lease
      return false if collector_running?(container) && lease.expires_at > Time.current

      removed = stop_and_remove_container(container, "collector", project_id, backend:)
      collector_run.remove_container_lease!(token: lease.token) if removed
      removed
    end
  end

  # A container with no resolvable owner was created before lease labels
  # existed, or its CollectorRun was destroyed with its project. No lease can
  # be verified, so a stopped one keeps the pre-lease age rule and a running
  # one is retained for an operator.
  # @spec KNOWLEDGE-019
  def cleanup_unowned_collector_container(container, project_id:, backend:)
    return unknown_collector_ownership!(container, backend:) if collector_running?(container)
    return false if container_created_at(container) > COLLECTOR_STALE_AFTER.ago

    stop_and_remove_container(container, "collector", project_id, backend:)
  end

  def collector_container_lease_for(container, backend:, collector_run:)
    labels = container.info.fetch("Labels", {})
    return unless labels["paid.collector_lease_token"].present? && labels["paid.collector_host"] == backend.identifier

    collector_run.container_lease_for(token: labels["paid.collector_lease_token"], host: backend.identifier)
  end

  def collector_run_for(container)
    id = container.info.dig("Labels", "paid.collector_run_id")
    CollectorRun.find_by(id: id) if id.present?
  end

  def collector_running?(container)
    state = container.info["State"]
    state.is_a?(Hash) ? state["Running"] == true : state == "running"
  end

  def unknown_collector_ownership!(container, backend:)
    Rails.logger.warn(message: "container_manager.collector_ownership_unknown",
      container_id: container.id, backend: backend.identifier,
      project_id: container.info.dig("Labels", "paid.project_id"))
    false
  end

  def container_created_at(container)
    Time.zone.parse(container.info.fetch("Created").to_s)
  rescue ArgumentError, KeyError
    Time.zone.at(0)
  end

  def collector_volume_names_for(container)
    Array(container.info["Mounts"]).filter_map do |mount|
      mount["Name"] if mount["Type"] == "volume" && mount["Name"].to_s.start_with?(COLLECTOR_VOLUME_PREFIX)
    end
  end

  def collector_volume_stale?(volume)
    created_at = collector_volume_created_at(volume)
    return false if created_at.nil?

    created_at < COLLECTOR_STALE_AFTER.ago
  end

  def collector_volume_created_at(volume)
    labels = volume.info["Labels"] if volume.info.respond_to?(:[])
    labels ||= {}
    labeled_time = labels["paid.created_at"]
    return Time.zone.parse(labeled_time.to_s) if labeled_time.present?

    created_at = volume.info.respond_to?(:[]) && volume.info["CreatedAt"]
    return if created_at.blank?

    Time.zone.parse(created_at.to_s)
  rescue ArgumentError
    nil
  end

  def claimed_pool_entry_active?(entry)
    agent_run = entry.agent_run
    agent_run&.status.in?(AgentRun::UNFINISHED_STATUSES) || agent_run&.container_retained?
  end

  def agent_runs_for_backend(backend, scope)
    return scope.where(container_host: backend.identifier) if backend.remote?

    scope.where(container_host: [ nil, "" ] + backend.all_host_identifiers)
  end

  def pool_entries_for_backend(backend)
    scope = ContainerPoolEntry.all
    return scope.where(container_host: backend.identifier) if backend.remote?

    scope.where(container_host: [ nil, "" ] + backend.all_host_identifiers)
  end
end
