# frozen_string_literal: true

module Containers
  # Resolves container host placement attributes for a new AgentRun.
  #
  # Extracted from Projects::AgentRunsController so the lid_planning path in
  # ProjectsController can reuse the same resolution logic (RDR-051 phase 3).
  #
  # Callers that catch InvalidDockerHostSelectionError SHOULD surface the
  # message to the user as an alert.
  class ResolveHostForRun
    InvalidDockerHostSelectionError = Class.new(StandardError)

    def self.call(...)
      new(...).call
    end

    # @spec RUNNER-FALLBACK-027
    def self.for_queue(**options)
      attributes = call(**options)
      selection = attributes.dig(:external_metadata, "container_host_selection")
      { container_host: nil, external_metadata: selection&.key?("explicit_host") ? attributes[:external_metadata] : {} }
    end

    def initialize(project:, runner:, account:, requested_container_host: nil)
      @project = project
      @runner = runner
      @account = account
      @requested_container_host = requested_container_host
    end

    # Returns { container_host: String|nil, external_metadata: Hash|nil }.
    # external_metadata is only present when non-empty.
    # @spec CONTAINER-RUNTIME-002
    def call
      selected_host = resolve_identifier
      metadata = selection_metadata(selected_host)

      if capacity_aware_fallback?
        selected_host = nil
      end

      attributes = { container_host: selected_host }
      attributes[:external_metadata] = metadata if metadata.present?
      attributes
    end

    private

    attr_reader :project, :runner, :account, :requested_container_host

    def capacity_aware_fallback?
      requested_container_host.blank? &&
        project.effective_preferred_docker_host_identifier.present? &&
        account.tenant_setting&.docker_host_fallback_behavior == HostRegistry::FALLBACK_CAPACITY_AWARE
    end

    def resolve_identifier
      eligible = docker_host_selection_context[:eligible_hosts].index_by(&:identifier)

      if requested_container_host.present?
        requested = eligible[requested_container_host]
        raise InvalidDockerHostSelectionError, "Please choose a healthy compatible Docker host." unless requested

        return requested.identifier
      end

      preferred_identifier = project.effective_preferred_docker_host_identifier
      preferred_host = eligible[preferred_identifier]
      return preferred_host.identifier if preferred_host

      fallback_behavior = account.tenant_setting&.docker_host_fallback_behavior
      return nil unless preferred_identifier.present? && fallback_behavior == HostRegistry::FALLBACK_FIRST_HEALTHY

      eligible.values.find(&:fallback_eligible?)&.identifier
    end

    def selection_metadata(selected_host)
      if requested_container_host.present?
        return { "container_host_selection" => { "explicit_host" => selected_host } }
      end

      preferred_identifier = project.effective_preferred_docker_host_identifier.presence
      return {} if preferred_identifier.blank?

      selection = { "preferred_host" => preferred_identifier }
      fallback_behavior = account.tenant_setting&.docker_host_fallback_behavior
      selection["fallback"] = fallback_behavior if fallback_behavior.present?

      { "container_host_selection" => selection }
    end

    def docker_host_selection_context
      auth_source = runner&.subscription? ? subscription_auth_source_for(runner) : nil
      {
        auth_source: auth_source,
        eligible_hosts: eligible_docker_hosts(auth_source)
      }
    end

    def eligible_docker_hosts(auth_source)
      docker_host_scope(auth_source).ordered.select do |host|
        docker_host_eligible?(host, auth_source)
      end
    end

    def docker_host_eligible?(host, auth_source)
      return true if auth_source.nil?

      subscription_auth_eligible?(host, auth_source).eligible?
    end

    def subscription_auth_eligible?(host, auth_source)
      Runners::SubscriptionAuthEligibility.call(
        backend: docker_host_backend_capabilities(host),
        auth_source: auth_source,
        proxy_reachable: host.required_network_status == "ready"
      )
    end

    def docker_host_backend_capabilities(host)
      Struct.new(:identifier, :supports_host_paths?).new(host.identifier, host.local?)
    end

    def docker_host_scope(auth_source)
      return account.docker_hosts.placement_ready_for_agent_runs if unrestricted_network_required?(auth_source)

      account.docker_hosts.placement_ready_for_restricted_agent_runs
    end

    def unrestricted_network_required?(auth_source)
      runner&.requires_direct_outbound? ||
        auth_source&.managed?
    end

    def subscription_auth_source_for(runner)
      Runners::SubscriptionAuthEligibility.resolve_source(account: account, runner_key: runner.runner_key)
    end
  end
end
