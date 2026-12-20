# frozen_string_literal: true

require "docker-api"

# Second-chance cleanup for Docker resources after an agent run completes.
#
# Enqueued by EnqueueJanitorActivity at the end of AgentExecutionWorkflow.
# If the in-workflow cleanup activities succeeded, this job is a fast no-op.
# If they failed (e.g. transient Docker daemon outage), this job provides a
# second attempt at container and volume removal, with retries handled by
# the job's retry policy.
class AgentRunResourceJanitorJob < ApplicationJob
  queue_as :within_30_seconds

  retry_on Docker::Error::DockerError, wait: :polynomially_longer, attempts: 3

  VOLUME_PREFIX = "paid-workspace-"

  def perform(agent_run_id, execution_resource_id: nil)
    agent_run = AgentRun.find_by(id: agent_run_id)
    return unless agent_run
    agent_run.with_lock do
      return unless agent_run.finished?
      return if agent_run.status.in?(AgentRun::DEDUP_BLOCKING_STATUSES)
      reserve_existing_workspace(agent_run) unless agent_run.container_retained?
      return if agent_run.container_retained? && !agent_run.workspace_only_retention?

      tracked_resource = ExecutionResource.environments.lock(execution_resource_id.present?).find_by(agent_run: agent_run)
      if execution_resource_id
        return unless targeted_resource_ready?(tracked_resource, execution_resource_id, agent_run)
      end
      fallback_resource = tracked_resource if execution_resource_id
      resource_snapshot = captured_resource_snapshot(agent_run, fallback_resource: fallback_resource)
      resource_was_active = tracked_resource&.active?
      ExecutionResource.schedule_cleanup_for!(agent_run: agent_run)
      container_cleaned = cleanup_container(agent_run, fallback_resource: fallback_resource)
      volume_cleaned = agent_run.container_retained? ? false : cleanup_volume(agent_run)
      cleanup_succeeded = resource_was_active || container_cleaned || volume_cleaned
      # @spec EXEC-USAGE-009
      # Backfill usage even when a previous pass removed resources before its
      # usage write failed. The recorder ignores runs that never provisioned.
      record_execution_usage(agent_run, resource_snapshot)
      if cleanup_succeeded
        ExecutionResource.mark_cleaned_for!(agent_run: agent_run)
      end

      Rails.logger.info(
        message: "container_manager.janitor_complete",
        agent_run_id: agent_run_id,
        container_host: agent_run.container_host,
        workspace_volume_host: agent_run.workspace_volume_host,
        container_cleaned: container_cleaned,
        volume_cleaned: volume_cleaned
      )
    end
  rescue Docker::Error::DockerError => e
    ExecutionResource.record_cleanup_failure_for!(agent_run: agent_run, error: e) if agent_run
    raise
  end

  private

  def targeted_resource_ready?(resource, expected_id, agent_run)
    resource&.id == expected_id && resource.runner_type == "local_docker" && resource.cleanup_pending? &&
      (resource.next_cleanup_at.nil? || resource.next_cleanup_at <= Time.current) &&
      resource.host == agent_run.workspace_volume_host &&
      (agent_run.container_id.blank? || agent_run.container_id == resource.identifier)
  end

  def reserve_existing_workspace(agent_run)
    return unless agent_run.status.in?(Containers::RetainFailedWorkspace::FAILURE_STATUSES)
    return unless agent_run.started_at.present? && agent_run.create_pr_goal?
    return if ExecutionRunners::WorkspaceStrategy.from_agent_run(agent_run).bind_mount?

    entries = ContainerPoolEntry.claimed.where(agent_run:, project_id: agent_run.project_id)
    entry = if agent_run.container_id.present?
      entries.find_by(container_id: agent_run.container_id)
    else
      entries.order(claimed_at: :desc, id: :desc).first
    end
    volume_name = entry&.workspace_volume || ExecutionRunners::LocalDockerRunner.workspace_volume_name_for(agent_run.id)
    backend = Containers.backend_for(entry&.container_host || agent_run.workspace_volume_host)
    Containers::RetainFailedWorkspace.before_workspace_cleanup(agent_run:, volume_name:, backend:)
  rescue Docker::Error::NotFoundError
    nil
  end

  def captured_resource_snapshot(agent_run, fallback_resource: nil)
    {
      container_id: agent_run.container_id.presence || fallback_resource&.identifier,
      container_host: agent_run.workspace_volume_host
    }
  end

  def record_execution_usage(agent_run, resource_snapshot)
    agent_run.record_execution_usage_after_cleanup!(
      container_id: resource_snapshot[:container_id],
      container_host: resource_snapshot[:container_host]
    )
  end

  def cleanup_container(agent_run, fallback_resource: nil)
    container_id = agent_run.container_id.presence || fallback_resource&.identifier
    return false if container_id.blank?

    host = agent_run.container_host.presence || fallback_resource&.host
    backend = Containers.backend_for(host)
    begin
      container = backend.get_container(container_id)
      begin
        backend.stop_container(container, timeout: 10)
      rescue Docker::Error::NotFoundError, Docker::Error::ClientError
        # Already stopped or gone
      end
      backend.delete_container(container, force: true, v: true)
    rescue Docker::Error::NotFoundError
      # Container already removed — clear the stale reference
    end

    agent_run.update_columns(container_id: nil) if agent_run.container_id.present?
    true
  rescue Docker::Error::DockerError => e
    Rails.logger.warn(
      message: "container_manager.janitor_container_failed",
      agent_run_id: agent_run.id,
      container_id: container_id,
      container_host: host,
      error_class: e.class.name,
      error: e.message
    )
    raise
  end

  def cleanup_volume(agent_run)
    return false if ExecutionRunners::WorkspaceStrategy.from_agent_run(agent_run).bind_mount?

    volume_name = "#{VOLUME_PREFIX}#{agent_run.id}"
    # container_host is blank from claim time until a backend records a real
    # resource, so resolve the owning host via workspace_volume_host — which
    # falls back to the planned admission host — to avoid probing the local
    # backend and leaking a remote volume when a worker died mid-provision.
    host = agent_run.workspace_volume_host
    backend = Containers.backend_for(host)
    backend.delete_volume(backend.get_volume(volume_name, host: host))
    true
  rescue Docker::Error::NotFoundError
    true # Volume already removed — treat as successfully cleaned
  rescue Docker::Error::DockerError => e
    Rails.logger.warn(
      message: "container_manager.janitor_volume_failed",
      agent_run_id: agent_run.id,
      volume_name: "#{VOLUME_PREFIX}#{agent_run.id}",
      container_host: host,
      error_class: e.class.name,
      error: e.message
    )
    raise
  end
end
