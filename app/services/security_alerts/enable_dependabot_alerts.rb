# frozen_string_literal: true

module SecurityAlerts
  class EnableDependabotAlerts
    Result = Data.define(:status)

    def self.call(...) = new(...).call

    def initialize(project:)
      @project = project
    end

    # @spec DEPENDABOT-COVERAGE-002
    def call
      enabled = alerts_enabled?
      client.enable_dependabot_alerts(project.full_name) unless enabled
      verify_enabled!
      alerts = client.dependabot_alerts(project.full_name)
      SecurityAlerts::ProcessDependabotAlerts.new(project).call(alerts)
      record_verified_discovery
      resolve_ingestion_notification

      Result.new(enabled ? :already_enabled : :enabled)
    end

    private

    attr_reader :project

    def client = project.client

    # A 404 after any PAT fallback still ran means no credential can see the
    # setting; GitHub reports that same 404 for disabled alerts, so treat it
    # as disabled rather than a credentials failure.
    def alerts_enabled?
      client.dependabot_alerts_enabled?(project.full_name)
    rescue GithubClient::NotFoundError
      false
    end

    def verify_enabled!
      return if alerts_enabled?

      raise GithubClient::ApiError.new("GitHub did not confirm Dependabot alerts are enabled for #{project.full_name}.")
    end

    def record_verified_discovery
      project.update_columns(
        last_dependabot_scan_at: Time.current,
        dependabot_permission_error_at: nil,
        dependabot_fetch_error_at: nil
      )
    end

    def resolve_ingestion_notification
      Notifications::Resolve.call(
        account: project.account,
        source: "dependabot_alert_coverage_ingestion",
        subject: project
      )
    end
  end
end
