# frozen_string_literal: true

module ExceptionHandler
  # Resolves only declared control-plane routes. The affected project's
  # repository and exception contents are intentionally not routing inputs.
  class PlatformDefectRouter
    ROUTES = {
      "knowledge_collection" => :platform_defect_project
    }.freeze

    def self.call(account:, route:)
      new(account:, route:).call
    end

    def initialize(account:, route:)
      @account = account
      @route = route.to_s
    end

    def call # @spec EXCEPTION-NOTIFY-006 EXCEPTION-NOTIFY-007
      association = ROUTES[@route]
      project = @account.public_send(association) if association
      return project if project&.account_id == @account.id && project.client

      Rails.logger.warn(
        message: "exception_handler.platform_defect_route_unresolved",
        account_id: @account.id,
        route: @route,
        configured_project_id: project&.id
      )
      nil
    rescue Github::AppInstallation::Error => e
      Rails.logger.warn(
        message: "exception_handler.platform_defect_route_unresolved",
        account_id: @account.id,
        route: @route,
        configured_project_id: project&.id,
        resolution_error: e.class.name
      )
      nil
    end
  end
end
