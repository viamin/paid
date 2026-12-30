# frozen_string_literal: true

# @spec AUTO-MERGE-023 PARTIAL-CLOSEOUT-077
class DesignDeliveryJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

  self.perform_timeout = 120
  good_job_control_concurrency_with(
    enqueue_limit: 1, perform_limit: 1, key: -> { "design_delivery:#{arguments.first}:#{arguments.second}" }
  )

  def perform(project_id, authorization_id)
    authorization = DesignDeliveryAuthorization.unfinished.find_by(project_id:, id: authorization_id)
    return unless authorization

    outcome = DesignDeliveries::FollowThrough.call(authorization:)
    authorization.update!(last_outcome: outcome.to_s)
    Rails.logger.info(message: "design_delivery.finished", project_id:, authorization_id:, outcome:)
  rescue GithubClient::Error, Faraday::Error => error
    authorization&.update!(last_outcome: "provider_unavailable")
    Rails.logger.warn(message: "design_delivery.provider_unavailable", project_id:, authorization_id:, error_class: error.class.name)
  end

  private

  def tenant_account = Project.find_by(id: arguments.first)&.account
end
