# frozen_string_literal: true

module AgentRuns
  # Resolves a tentative dispatch candidate. The queue claim persists ownership.
  # @spec RUNNER-FALLBACK-027
  class BindRunner
    def self.call(...)
      new(...).call
    end

    def initialize(agent_run:, exclude_runner_ids: [], disabled_runner_ids: nil, logger: nil)
      @agent_run = agent_run
      @exclude_runner_ids = Array(exclude_runner_ids)
      @disabled_runner_ids = disabled_runner_ids
      @logger = logger
    end

    # Returns the resolved Runner, or nil when no runnable runner can serve
    # this run. The run's +agent_type+ is updated in place to the agent type
    # of the resolved runner (auto-pick accepts any healthy runner).
    def call
      return nil if agent_run.runner_id.present?

      resolved_runner_id, resolved_agent_type = AgentRuns::RunnerResolver.call(
        project: agent_run.project,
        goal: agent_run.goal,
        requested_runner_id: agent_run.external_metadata["requested_runner_id"],
        exclude_runner_ids: exclude_runner_ids,
        disabled_runner_ids: disabled_runner_ids,
        effective_runner: agent_run.effective_runner,
        required_zdr: agent_run.external_metadata.to_h["zdr_required"],
        logger: logger
      )

      runner = Runner.kept_only.find_by(id: resolved_runner_id)
      return nil unless runner

      apply_resolution!(runner, resolved_agent_type)
      ExecutionAuditEvents::Lifecycle.record(
        event_name: "execution.runner_selected",
        actor_id: "agent_runs.bind_runner",
        agent_run: agent_run,
        runner: runner,
        metadata: {
          resolved_runner_id: runner.id,
          resolved_agent_type: resolved_agent_type
        }
      )
      runner
    rescue ActiveRecord::RecordInvalid => e
      # The resolved runner/agent_type failed model validation (e.g. an
      # agent_type that drifted out of AGENT_TYPES). Persisting it would write
      # an unclaimable run that later raises RecordInvalid on claim and stalls
      # the queue. Return nil so the run is parked/skipped like any other
      # unbindable run instead.
      Rails.logger.error(
        message: "bind_runner.invalid_resolution",
        agent_run_id: agent_run.id,
        runner_id: runner&.id,
        error: e.message
      )
      nil
    end

    private

    attr_reader :agent_run, :exclude_runner_ids, :disabled_runner_ids, :logger

    def apply_resolution!(runner, resolved_agent_type)
      target_agent_type = resolved_agent_type.presence ||
        Runner.agent_type_for(runner.runner_key) ||
        agent_run.agent_type

      updates = { runner_id: runner.id }
      updates[:agent_type] = target_agent_type unless target_agent_type == agent_run.agent_type

      agent_run.assign_attributes(updates)
      raise ActiveRecord::RecordInvalid, agent_run unless agent_run.valid?
    end
  end
end
