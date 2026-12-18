# frozen_string_literal: true

module Capacity
  class RequestedResources
    DISK_BYTES_DEFAULT = ExecutionRunners::WorkspaceStrategy.default_writable_dirs.sum(&:size_bytes)

    class << self
      def for_context(user:, project:, external_metadata: nil, container_host: nil)
        request = request_from(external_metadata)
        container_host = nil if request&.dig("memory_bytes").to_i.positive?
        defaults = defaults_for(user: user, project: project, container_host: container_host)
        normalize(request, defaults: defaults) || defaults
      end

      def for_agent_run(agent_run)
        owner = agent_run.project&.effective_owner
        # Older in-flight runs without a snapshot keep their original user-based
        # estimate. New host defaults apply only to unstarted candidates.
        host = agent_run.workspace_volume_host if agent_run.queued? && agent_run.temporal_workflow_id.blank? && agent_run.container_id.blank?
        request = request_from(agent_run.external_metadata)
        host = nil if request&.dig("memory_bytes").to_i.positive?
        defaults = defaults_for(user: owner, project: agent_run.project, container_host: host)
        normalize(request, defaults: defaults, agent_run: agent_run) || defaults
      end

      def persistable_for(agent_run)
        for_agent_run(agent_run).transform_keys(&:to_s).merge(
          "workload_requested" => workload_requested?(request_from(agent_run.external_metadata))
        )
      end

      def workload_requested?(request)
        return false unless request.is_a?(Hash) && request.present?
        return request["workload_requested"] if request.key?("workload_requested")

        request["profile"].present? || %w[cpu_quota memory_bytes disk_bytes].any? { |key| request[key].to_i.positive? }
      end

      def sum_for(scope)
        sum_runs(scope.includes(project: { created_by: :user_setting }).to_a)
      end

      def sum_runs(runs)
        runs.each_with_object(zero) do |run, totals|
          add!(totals, for_agent_run(run))
        end
      end

      def zero
        {
          cpu_quota: 0,
          memory_bytes: 0,
          disk_bytes: 0
        }
      end

      private

      def request_from(external_metadata)
        return unless external_metadata.is_a?(Hash)

        request = external_metadata["requested_resources"]
        request if request.is_a?(Hash)
      end

      def defaults_for(user:, project:, container_host: nil)
        {
          cpu_quota: Containers::Provision::DEFAULTS[:cpu_quota].to_i,
          memory_bytes: host_memory_bytes(account_id: project&.account_id || user&.account_id, identifier: container_host) ||
            user&.settings&.container_memory_bytes.presence || Containers::Provision::DEFAULTS[:memory_bytes].to_i,
          disk_bytes: DISK_BYTES_DEFAULT,
          profile: nil
        }
      end

      def host_memory_bytes(account_id:, identifier:)
        return if account_id.blank? || identifier.blank?

        host = DockerHost.select(:metadata).find_by(account_id: account_id, identifier: identifier)
        host&.default_agent_memory_bytes
      end

      def normalize(raw, defaults:, agent_run: nil)
        return if raw.blank?

        profile_name = raw["profile"].to_s.presence
        preset = if profile_name.present?
          ExecutionRunners::ExecutionResources.profile(profile_name)
        end

        {
          cpu_quota: raw["cpu_quota"].to_i.nonzero? || preset&.cpu_quota || defaults[:cpu_quota],
          memory_bytes: raw["memory_bytes"].to_i.nonzero? || preset&.memory_bytes || defaults[:memory_bytes],
          disk_bytes: raw["disk_bytes"].to_i.nonzero? || preset&.disk_bytes || defaults[:disk_bytes],
          profile: profile_name
        }
      rescue ArgumentError => e
        Rails.logger.warn(
          message: "capacity.requested_resources.unknown_profile",
          profile_name: profile_name,
          error: e.message,
          agent_run_id: agent_run&.id
        )
        requested_with_default_fallback(raw, defaults: defaults)
      end

      # An unknown profile must not zero out the request: admission and
      # accounting would treat the run as free while execution still consumes
      # the provisioner defaults. Explicit numeric overrides survive; fields
      # the requester left unset fall back to the usual default request
      # (CONTAINER-RUNTIME-027).
      def requested_with_default_fallback(raw, defaults:)
        {
          cpu_quota: raw["cpu_quota"].to_i.nonzero? || defaults[:cpu_quota],
          memory_bytes: raw["memory_bytes"].to_i.nonzero? || defaults[:memory_bytes],
          disk_bytes: raw["disk_bytes"].to_i.nonzero? || defaults[:disk_bytes],
          profile: nil
        }
      end

      def add!(totals, requested)
        totals[:cpu_quota] += requested[:cpu_quota].to_i
        totals[:memory_bytes] += requested[:memory_bytes].to_i
        totals[:disk_bytes] += requested[:disk_bytes].to_i
      end
    end
  end
end
