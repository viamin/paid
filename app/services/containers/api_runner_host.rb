# frozen_string_literal: true

module Containers
  class ApiRunnerHost
    # @spec CONTAINER-RUNTIME-089
    def self.for(project:, registry: Containers.host_registry)
      project.account.tenant_setting&.api_runner_docker_host_identifier.presence || registry.api_key_default_host
    end
  end
end
