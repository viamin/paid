# frozen_string_literal: true

module Tools
  # @spec ONBOARD-CHAT-005 ONBOARD-CHAT-012 ONBOARD-CHAT-016
  class GetAccountCapabilities < BaseTool
    authorize :show?, ->(_args) { current_user.account }, policy_class: ApplicationPolicy

    def self.tool_name = "get_account_capabilities"
    def self.description = "List connected GitHub, tracker, and Docker capabilities without secrets."

    def perform
      {
        github_app: github_app,
        github_installations: account.github_installations.active.map { |item| installation_capability(item) },
        github_tokens: account.github_tokens.active.map { |item| token_capability(item) },
        tracker_configurations: policy_scope(TrackerConfiguration).map { |item| item.attributes.slice("id", "tracker_type", "base_url", "enabled", "configurable_type", "configurable_id") },
        docker_hosts: account.docker_hosts.map { |item| item.attributes.slice("id", "display_name", "identifier", "readiness_status", "last_checked_at", "enabled") }
      }
    end

    private

    def github_app
      configured = Github::AppRegistry.configured?

      {
        configured: configured,
        install_url: configured ? "/github_app/install" : nil,
        credential_settings_url: "/github_tokens/new"
      }
    end

    def installation_capability(installation)
      # cached_repositories also refreshes an unsynchronized cache: a
      # callback-created installation persists no repositories from the REST
      # /app/installations/:id payload, so a raw read would stay pending
      # forever. Derive the status after the attempt — a failed or
      # impossible sync leaves repositories_synced_at nil (pending).
      repositories = installation.cached_repositories

      {
        id: installation.id,
        name: installation.display_name,
        repositories: repositories,
        repository_access_status: installation.repositories_synced_at.present? ? "available" : "pending"
      }
    end

    def token_capability(token)
      token.attributes.slice("id", "name", "validation_status", "expires_at").merge("repositories" => token.accessible_repositories)
    end
  end
end
