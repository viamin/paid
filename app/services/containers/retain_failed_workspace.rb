# frozen_string_literal: true

require "open3"

module Containers
  # Protects uninspected work; it never attests that the workspace contains a result.
  # @spec CONTAINER-RUNTIME-092
  class RetainFailedWorkspace
    DEFAULT_RETENTION_HOURS = 4
    LOW_DISK_RETENTION_HOURS = 1
    LOW_DISK_THRESHOLD_PERCENT = 85
    KEY = "failed_workspace_retention"
    FAILURE_STATUSES = %w[failed retried timeout auth_expired token_budget_exceeded].freeze
    ELIGIBLE_STATUSES = (FAILURE_STATUSES + [ "running" ]).freeze

    def self.call(agent_run:, container_id:, reason:)
      agent_run.with_lock do
        return false unless agent_run.create_pr_goal? && agent_run.started_at.present? &&
          agent_run.status.in?(ELIGIBLE_STATUSES) && container_id.present? && agent_run.container_id == container_id
        return false if ExecutionRunners::WorkspaceStrategy.from_agent_run(agent_run).bind_mount?

        pool_entry = ContainerPoolEntry.claimed.find_by(agent_run:, project_id: agent_run.project_id, container_id:)
        reserve_locked(agent_run:, container_id:, reason:, pool_entry:)
      end
    end

    # The caller has discovered this volume on its recorded owning backend.
    def self.before_workspace_cleanup(agent_run:, volume_name:, backend:)
      agent_run.with_lock do
        return false unless agent_run.create_pr_goal? && agent_run.started_at.present? &&
          agent_run.status.in?(FAILURE_STATUSES)
        return false if ExecutionRunners::WorkspaceStrategy.from_agent_run(agent_run).bind_mount?
        return false if expired_for_current_execution?(agent_run)

        pool_entry = ContainerPoolEntry.claimed.find_by(agent_run:, project_id: agent_run.project_id, workspace_volume: volume_name)
        canonical_name = ExecutionRunners::LocalDockerRunner.workspace_volume_name_for(agent_run.id)
        return false unless volume_name == canonical_name || pool_entry&.project_id == agent_run.project_id

        host = pool_entry&.container_host || agent_run.workspace_volume_host
        return false unless host.to_s == backend.identifier.to_s ||
          (host.blank? && !backend.remote?) || backend.all_host_identifiers.include?(host) || backend.owns_host?(host)

        backend.get_volume(volume_name, host:)
        reserve_locked(agent_run:, container_id: agent_run.container_id, reason: "cleanup_backstop", pool_entry:)
      end
    rescue Docker::Error::NotFoundError
      false
    rescue Docker::Error::DockerError
      false
    end

    def self.reserve_locked(agent_run:, container_id:, reason:, pool_entry:)
      metadata = agent_run.external_metadata.to_h
      started_at = agent_run.started_at.utc.iso8601(6)
      previous = metadata[KEY].to_h
      return agent_run.container_retained? if previous["execution_started_at"] == started_at

      hours = disk_pressure? ? LOW_DISK_RETENTION_HOURS : DEFAULT_RETENTION_HOURS
      expiry = agent_run.container_retained_until
      new_execution = previous["execution_started_at"].present?
      if expiry.nil? || new_execution
        failure_at = agent_run.status.in?(FAILURE_STATUSES) ? agent_run.completed_at : nil
        expiry = (failure_at || Time.current) + hours.hours
      end
      return false unless expiry.future?

      reservation = {
        "execution_started_at" => started_at, "container_id" => container_id,
        "workspace_volume" => pool_entry&.workspace_volume || ExecutionRunners::LocalDockerRunner.workspace_volume_name_for(agent_run.id),
        "host" => pool_entry&.container_host || agent_run.workspace_volume_host, "reason" => reason,
        "inspection_status" => "pending",
        "workspace_only" => new_execution || !agent_run.container_retained? || previous["workspace_only"] == true, "retained_until" => expiry.utc.iso8601(6)
      }
      agent_run.update!(container_retained_until: expiry, external_metadata: metadata.merge(KEY => reservation))
      agent_run.log!("system", "container.workspace_retained", metadata: reservation)
      true
    end
    private_class_method :reserve_locked

    def self.expired_for_current_execution?(agent_run)
      expiry = agent_run.container_retained_until
      previous_start = agent_run.external_metadata.dig(KEY, "execution_started_at")
      expiry.present? && !expiry.future? &&
        (previous_start.blank? || previous_start == agent_run.started_at&.utc&.iso8601(6))
    end
    private_class_method :expired_for_current_execution?

    def self.summary_for(agent_run)
      reservation = agent_run.external_metadata[KEY]
      return unless reservation.is_a?(Hash)

      reservation.slice("workspace_volume", "host", "reason", "inspection_status", "execution_started_at").merge(
        "active" => agent_run.failed_workspace_retained?, "retained_until" => reservation["retained_until"])
    end

    def self.disk_pressure?
      stdout, _stderr, status = Open3.capture3("df", "--output=pcent", "/")
      return false unless status.success?

      stdout.lines.last.to_s.strip.delete_suffix("%").to_i >= LOW_DISK_THRESHOLD_PERCENT
    rescue StandardError
      false
    end
  end
end
