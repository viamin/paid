# frozen_string_literal: true

module Activities
  # Sets a retention TTL on the agent run's container so that cleanup is
  # deferred for post-failure diagnostics and possible work recovery.
  #
  # Called from the AgentExecutionWorkflow ensure block when the agent step
  # completed successfully but the workflow failed for an unknown reason.
  class RetainContainerActivity < BaseActivity
    activity_name "RetainContainer"

    CLAIM_KEY = "diagnostic_retention_claim"

    DEFAULT_RETENTION_HOURS = Containers::RetainFailedWorkspace::DEFAULT_RETENTION_HOURS
    LOW_DISK_RETENTION_HOURS = Containers::RetainFailedWorkspace::LOW_DISK_RETENTION_HOURS
    LOW_DISK_THRESHOLD_PERCENT = Containers::RetainFailedWorkspace::LOW_DISK_THRESHOLD_PERCENT

    # @spec CONTAINER-RUNTIME-048
    def execute(input)
      agent_run_id = input[:agent_run_id]
      agent_run = AgentRun.find_by(id: agent_run_id)
      unless agent_run
        logger.info(
          message: "agent_execution.retain_container_skipped_missing_run",
          agent_run_id: agent_run_id
        )
        return { agent_run_id: agent_run_id, retained: false }
      end

      reservation = reserve_retention(agent_run)
      return { agent_run_id: agent_run_id, retained: false } unless reservation

      begin
        stop_retained_container(reservation)
      rescue StandardError
        restore_retention(agent_run.id, reservation)
        raise
      end

      return { agent_run_id:, retained: false } unless confirm_retention(agent_run, reservation)

      logger.info(
        message: "agent_execution.container_retained",
        agent_run_id: agent_run_id,
        container_id: reservation[:container_id],
        retained_until: reservation[:retained_until].iso8601,
        retention_hours: reservation[:retention_hours]
      )

      { agent_run_id: agent_run_id, retained: true, retained_until: reservation[:retained_until].iso8601 }
    end

    private

    def reserve_retention(agent_run)
      agent_run.with_lock do
        next unless agent_run.status.in?(%w[failed retried]) && agent_run.container_id.present?

        hours = compute_retention_hours
        expiry = agent_run.container_retained_until || hours.hours.from_now
        next unless expiry.future?
        expiry = expiry.change(usec: expiry.usec)

        reservation = {
          container_id: agent_run.container_id, container_host: agent_run.container_host,
          started_at: agent_run.started_at,
          claim: SecureRandom.uuid, previous_claim: agent_run.external_metadata[CLAIM_KEY],
          previous_workspace: agent_run.external_metadata[Containers::RetainFailedWorkspace::KEY],
          previous_expiry: agent_run.container_retained_until,
          retained_until: expiry, retention_hours: hours
        }
        metadata = agent_run.external_metadata.merge(CLAIM_KEY => reservation[:claim])
        workspace = metadata[Containers::RetainFailedWorkspace::KEY]
        if workspace.is_a?(Hash)
          metadata = metadata.merge(Containers::RetainFailedWorkspace::KEY => workspace.merge("workspace_only" => false))
        end
        agent_run.update!(container_retained_until: reservation[:retained_until], external_metadata: metadata)
        reservation
      end
    end

    def confirm_retention(agent_run, reservation)
      agent_run.with_lock do
        reservation_current?(agent_run, reservation) && agent_run.container_retained? && agent_run.status.in?(%w[failed retried])
      end
    end

    def reservation_current?(agent_run, reservation)
      agent_run.container_id == reservation[:container_id] && agent_run.container_host == reservation[:container_host] &&
        agent_run.started_at == reservation[:started_at] && agent_run.container_retained_until == reservation[:retained_until] &&
        agent_run.external_metadata[CLAIM_KEY] == reservation[:claim]
    end

    def restore_retention(agent_run_id, reservation)
      agent_run = AgentRun.find_by(id: agent_run_id)
      return unless agent_run

      agent_run.with_lock do
        return unless reservation_current?(agent_run, reservation)

        metadata = agent_run.external_metadata.except(CLAIM_KEY)
        metadata[CLAIM_KEY] = reservation[:previous_claim] if reservation[:previous_claim]
        workspace = metadata[Containers::RetainFailedWorkspace::KEY]
        previous = reservation[:previous_workspace]
        if workspace.is_a?(Hash) && previous.is_a?(Hash)
          restored = workspace.except("workspace_only")
          restored["workspace_only"] = previous["workspace_only"] if previous.key?("workspace_only")
          metadata = metadata.merge(Containers::RetainFailedWorkspace::KEY => restored)
        end
        agent_run.update!(container_retained_until: reservation[:previous_expiry], external_metadata: metadata)
      end
    end

    def stop_retained_container(reservation)
      backend = Containers.backend_for(reservation[:container_host])
      container_id = reservation[:container_id]
      container = backend.get_container(container_id)
      return if container.info.dig("State", "Running") == false

      # docker-api rescues ServerError in #stop and accepts a string timeout key.
      # Re-inspect through the backend rather than trusting its cached info.
      backend.stop_container(container, **{ "timeout" => 10 })
      return if backend.get_container(container_id).info.dig("State", "Running") == false

      raise Docker::Error::ServerError, "Retained container #{container_id} did not stop"
    end

    def compute_retention_hours
      if disk_pressure?
        LOW_DISK_RETENTION_HOURS
      else
        DEFAULT_RETENTION_HOURS
      end
    end

    def disk_pressure?
      Containers::RetainFailedWorkspace.disk_pressure?
    end
  end
end
