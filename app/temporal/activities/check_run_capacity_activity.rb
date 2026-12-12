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

      # @spec CONTAINER-RUNTIME-073
      # The chosen candidate is preserved through the workflow graph so this
      # advisory decision and eventual provisioning use the same backend.
      admission = admission_for(user:, project:, input:)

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

    def admission_for(user:, project:, input:)
      return no_eligible_host_admission if input.key?(:container_hosts) && input[:container_hosts].blank?

      last_admission = nil
      candidate_hosts(input, project).each do |selected_host|
        last_admission = Capacity::RunAdmission.call(
          user: user,
          project: project,
          goal: input[:goal],
          selected_host: selected_host,
          selected_host_limit: Containers.host_registry.host_limit_for(selected_host)
        )
        return last_admission if last_admission[:allowed]
        next if Capacity::RunAdmission::HOST_LOCAL_DENIAL_REASONS.include?(last_admission[:reason])

        return last_admission
      end
      last_admission
    end

    def candidate_hosts(input, project)
      hosts = Array(input[:container_hosts]).presence || [ input[:container_host] ]
      hosts.map do |host|
        host.presence || project.effective_preferred_docker_host_identifier.presence || Containers.host_registry.default_host
      end.uniq
    end

    def no_eligible_host_admission
      { allowed: false, reason: "no_eligible_container_host", selected_host: nil }
    end

    # BaseActivity normalizes Temporal inputs to symbol-keyed hashes
    def find_user_from_input(input)
      project_id = input[:project_id]
      return unless project_id

      Project.find_by(id: project_id)&.effective_owner
    end
  end
end
