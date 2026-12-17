# frozen_string_literal: true

module Containers
  class ApiRunnerHost
    # @spec CONTAINER-RUNTIME-089
    def self.for(project:, registry: Containers.host_registry)
      preference = project.account.tenant_setting&.api_runner_docker_host_identifier.presence
      return registry.api_key_default_host unless preference
      return preference if registry.host(preference)

      raise ArgumentError, "account API runner host #{preference.inspect} is not configured"
    end
  end
end
