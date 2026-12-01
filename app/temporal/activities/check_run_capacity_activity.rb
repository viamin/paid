# frozen_string_literal: true

module Activities
  class CheckRunCapacityActivity < BaseActivity
    activity_name "CheckRunCapacity"

    def execute(input)
      user = find_user_from_input(input)
      project = Project.find_by(id: input[:project_id]) if input[:project_id]

      unless user
        logger.warn(
          message: "concurrency.owner_not_found",
          project_id: input[:project_id]
        ) if input[:project_id]

        return {
          has_capacity: false,
          user_active_count: nil,
          max_concurrent_runs: nil,
          effective_max_concurrent_runs: nil,
          reason: "owner_not_found"
        }
      end

      # `container_host` scopes the hardware (user/project) concurrency check
      # to a specific execution host (CONTAINER-RUNTIME-073). The production
      # caller — GitHubPollWorkflow's planning/feature-orchestration gating —
      # runs this advisory check before placement is resolved, so it passes
      # none: host selection for the resulting runs happens downstream
      # (ProcessRunQueueJob / provisioning) and may differ per runner. Per
      # CONTAINER-RUNTIME-073 unresolved placement falls back to a known default
      # (the project's preferred/default host) rather than resolving a host
      # eagerly here, which would duplicate the downstream selection (deferred
      # by RDR-083) and could scope the check to a host the run never uses. A
      # caller that has already selected a host passes it to scope the check.
      admission = Capacity::RunAdmission.call(
        user: user,
        project: project,
        goal: input[:goal],
        selected_host: input[:container_host]
      )

      logger.info(
        message: "concurrency.capacity_check",
        user_active_count: admission[:user_active_count],
        max_concurrent_runs: admission[:effective_max_concurrent_runs],
        global_active_count: admission[:global_active_count],
        global_max_concurrent_executions: admission[:global_max_concurrent_executions],
        has_capacity: admission[:allowed],
        reason: admission[:reason],
        mode: admission[:mode],
        selected_host: admission[:selected_host],
        hardware_scope: admission[:hardware_scope],
        tenant_user_scope: admission[:tenant_user_scope],
        available_memory_bytes: admission[:available_memory_bytes]
      )

      {
        has_capacity: admission[:allowed],
        user_active_count: admission[:user_active_count],
        max_concurrent_runs: admission[:effective_max_concurrent_runs],
        effective_max_concurrent_runs: admission[:effective_max_concurrent_runs],
        global_active_count: admission[:global_active_count],
        global_max_concurrent_executions: admission[:global_max_concurrent_executions],
        global_available_slots: admission[:global_available_slots],
        selected_host: admission[:selected_host],
        hardware_scope: admission[:hardware_scope],
        tenant_user_scope: admission[:tenant_user_scope],
        reason: admission[:reason],
        available_memory_bytes: admission[:available_memory_bytes]
      }
    end

    private

    # BaseActivity normalizes Temporal inputs to symbol-keyed hashes
    def find_user_from_input(input)
      project_id = input[:project_id]
      return unless project_id

      Project.find_by(id: project_id)&.effective_owner
    end
  end
end
