# frozen_string_literal: true

module Activities
  # Checks whether a project has capacity for additional parallel agent runs.
  # Returns the number of available slots based on the project owner's
  # max_parallel_agents_per_project setting and current active run count.
  class CheckProjectRunCapacityActivity < BaseActivity
    activity_name "CheckProjectRunCapacity"

    def execute(input)
      project = Project.find_by(id: input[:project_id])
      unless project
        return { has_capacity: false, available_slots: 0, error: "project_not_found" }
      end

      user = project.effective_owner
      unless user
        logger.warn(
          message: "concurrency.project_owner_not_found",
          project_id: input[:project_id]
        )
        return { has_capacity: false, available_slots: 0, error: "owner_not_found" }
      end

      # `container_host` scopes the hardware (user/project) concurrency check
      # to a specific execution host (CONTAINER-RUNTIME-073). The production
      # caller — ParallelAgentExecutionWorkflow (via FeatureOrchestrationWorkflow)
      # — runs this advisory batch-sizing gate before placement is resolved, so
      # it passes none: each sub-task's child AgentExecutionWorkflow resolves its
      # own host at provisioning, and different runners may land on different
      # hosts. Per CONTAINER-RUNTIME-073 unresolved placement falls back to a
      # known default (the project's preferred/default host) rather than
      # resolving a host eagerly here, which would duplicate the downstream
      # ProcessRunQueueJob/provisioning selection (deferred by RDR-083) and
      # could scope the check to a host the batch never uses. A caller that has
      # already selected a host passes it to scope the check to that host.
      admission = Capacity::RunAdmission.call(
        user: user,
        project: project,
        goal: input[:goal],
        selected_host: input[:container_host]
      )
      max_parallel = user.settings.max_parallel_agents_per_project

      logger.info(
        message: "concurrency.project_capacity_check",
        project_id: input[:project_id],
        active_count: admission[:project_active_count],
        max_parallel: max_parallel,
        user_active_count: admission[:user_active_count],
        user_max: admission[:effective_max_concurrent_runs],
        effective_slots: admission[:available_slots],
        reason: admission[:reason],
        mode: admission[:mode],
        selected_host: admission[:selected_host],
        hardware_scope: admission[:hardware_scope],
        tenant_user_scope: admission[:tenant_user_scope],
        available_memory_bytes: admission[:available_memory_bytes]
      )

      {
        has_capacity: admission[:available_slots] > 0,
        available_slots: admission[:available_slots],
        project_active_count: admission[:project_active_count],
        max_parallel_per_project: max_parallel,
        user_active_count: admission[:user_active_count],
        max_concurrent_runs: admission[:effective_max_concurrent_runs],
        effective_max_concurrent_runs: admission[:effective_max_concurrent_runs],
        selected_host: admission[:selected_host],
        hardware_scope: admission[:hardware_scope],
        tenant_user_scope: admission[:tenant_user_scope],
        reason: admission[:reason],
        available_memory_bytes: admission[:available_memory_bytes]
      }
    end
  end
end
