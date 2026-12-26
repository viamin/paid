# frozen_string_literal: true

module Activities
  class CleanupContainerActivity < BaseActivity
    activity_name "CleanupContainer"

    # @spec CONTAINER-RUNTIME-092
    def execute(input)
      agent_run_id = input[:agent_run_id]
      agent_run = AgentRun.find_by(id: agent_run_id)
      unless agent_run
        logger.info(
          message: "agent_execution.cleanup_container_skipped_missing_run",
          agent_run_id: agent_run_id
        )
        return { agent_run_id: agent_run_id }
      end

      agent_run.with_lock do
        full_diagnostics = agent_run.container_retained? && !agent_run.workspace_only_retention?
        if full_diagnostics || AgentRun.capacity_inflight.exists?(agent_run.id)
          logger.info(message: "agent_execution.container_cleanup_deferred", agent_run_id:)
          return { agent_run_id:, cleaned: false }
        end

        track_phase(agent_run_id: agent_run_id, phase_key: "cleanup_execution_environment", phase_group: "cleanup", agent_run: agent_run) do
          cleaned = agent_run.cleanup_execution_environment(force: true)
          if cleaned == false
            logger.info(message: "agent_execution.container_cleanup_deferred", agent_run_id:)
            return { agent_run_id:, cleaned: false }
          end

          logger.info(
            message: "agent_execution.container_cleaned",
            agent_run_id: agent_run_id
          )

          { agent_run_id: agent_run_id }
        end
      end
    end
  end
end
