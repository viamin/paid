# frozen_string_literal: true

module Capacity
  # Admission and pre-start checks share one host-wide growth envelope.
  # @spec EXECUTION-ADMISSION-003
  class AgentMemoryReservation
    DEFAULT_ESTIMATED_MEMORY_BYTES = 4 * 1024 * 1024 * 1024

    class << self
      def call(host:)
        TenantContext.with_system_access do
          runs = AgentRun.capacity_inflight.where(
            "COALESCE(NULLIF(container_host, ''), COALESCE(external_metadata->>'planned_container_host', '')) IN (:scope)",
            scope: host_scope(host)
          ).includes(project: [ :account, { created_by: :user_setting } ]).to_a
          limits = latest_limits(runs)
          runs.sum { |run| reserved_bytes(run, limits[run.id]) }
        end
      end

      private

      def host_scope(host)
        backend = Containers.backend_for(host)
        identifiers = backend.all_host_identifiers.map(&:to_s)
        backend.remote? ? identifiers : identifiers + [ "" ]
      rescue Containers::Backends::Resolver::UnknownBackendError
        [ host.to_s ]
      end

      def latest_limits(runs)
        return {} if runs.empty?

        ContainerMetric.where(agent_run_id: runs.map(&:id))
          .select("DISTINCT ON (agent_run_id) agent_run_id, memory_limit_bytes")
          .order(:agent_run_id, recorded_at: :desc, id: :desc)
          .pluck(:agent_run_id, :memory_limit_bytes).to_h
      end

      def reserved_bytes(run, latest_limit)
        resources = RequestedResources.for_agent_run(run)
        reviewed = run.external_metadata.to_h["requested_resources"].is_a?(Hash) &&
          resources.values_at(:cpu_quota, :memory_bytes, :disk_bytes).all? { |amount| amount.is_a?(Integer) && amount.positive? }
        reserved = if reviewed
          resources.fetch(:memory_bytes)
        else
          [ run.project&.effective_owner&.settings&.container_memory_bytes.to_i, DEFAULT_ESTIMATED_MEMORY_BYTES ].max
        end
        [ latest_limit.to_i, reserved, run.peak_memory_bytes.to_i ].max
      end
    end
  end
end
