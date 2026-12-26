# frozen_string_literal: true

module AgentRuns
  class ProviderResolver < RunnerResolver
    def self.call(**kwargs)
      new(**normalize_legacy_kwargs(kwargs)).call
    end

    def self.selected_provider(project:, provider_id:)
      selected_runner(project: project, runner_id: provider_id)
    end

    def self.normalize_legacy_kwargs(kwargs)
      normalized = kwargs.dup
      requested_provider_id = normalized.delete(:requested_provider_id)
      normalized[:requested_runner_id] ||= requested_provider_id
      normalized
    end

    def initialize(**kwargs)
      super(**self.class.normalize_legacy_kwargs(kwargs))
    end

    private

    def container_executable_runner_keys
      ProviderSupport.container_executable_provider_keys
    end

    def container_executable_runner_key?(runner_key)
      ProviderSupport.container_executable_provider_key?(runner_key)
    end

    def runner_key_for_agent_type(agent_type)
      ProviderSupport.provider_key_for_agent_type(agent_type)
    end

    def agent_type_for_runner_key(runner_key)
      ProviderSupport.agent_type_for(runner_key)
    end

    def default_runner
      owner = project.effective_owner
      return unless owner

      settings = UserSettingsResolver.call(project: project, strict: false)
      selected_provider = selected_runner_from_settings(settings, owner)
      configured_provider = configured_runner_from_raw_settings(settings)
      base_provider = runnable_runner(selected_provider) || runnable_runner(configured_provider)
      fallback_provider = Provider.first_enabled_for_owner(owner)
      # Legacy provider resolution follows the same read-only contract as
      # RunnerResolver; selecting a credential must not provision a runner.
      base_provider || configured_provider || fallback_provider
    end

    def selected_runner_from_settings(settings, owner)
      return Provider.first_enabled_for_owner(owner) unless settings

      identifier = settings.select_automated_provider_identifier(goal: goal) ||
        settings.default_provider_identifier_for_goal(goal)
      Provider.for_identifier(settings.user, identifier)
    end

    def configured_runner_from_raw_settings(settings)
      return unless settings

      identifier = settings.default_agent_providers_by_goal[goal.to_s].presence || settings.default_agent_provider
      Provider.for_identifier(settings.user, identifier)
    end

    def runnable_runner(provider)
      return unless provider&.enabled_for_agent_runs?
      return unless runner_runnable?(provider)

      provider
    end

    def runner_for_id(provider_id)
      self.class.selected_provider(project: project, provider_id: provider_id)
    end

    def runner_runnable?(provider)
      ProviderSupport.container_executable_provider_key?(provider.provider_key)
    end

    def agent_type_runnable?(agent_type)
      return false if agent_type.blank?

      AgentRun::AGENT_TYPES.include?(agent_type) &&
        ProviderSupport.container_executable_provider_key?(Provider.provider_key_for_agent_type(agent_type))
    end

    def log_unrunnable_requested_runner
      logger&.warn(
        message: "agent_execution.requested_provider_not_runnable",
        project_id: project.id,
        requested_provider_id: requested_runner_id,
        requested_agent_type: requested_agent_type
      )
    end

    def fallback_from_settings
      enabled = Provider.first_enabled_for_owner(project.effective_owner)
      return [ enabled.id, Provider.agent_type_for(enabled.provider_key) ] if enabled

      first_key = ProviderSupport.container_executable_provider_keys.first
      agent_type = first_key ? Provider.agent_type_for(first_key) : "claude_code"
      [ nil, agent_type ]
    end
  end
end
