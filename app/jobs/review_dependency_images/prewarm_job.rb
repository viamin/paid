# frozen_string_literal: true

# @spec DEVELOPMENT-ENVIRONMENT-UPDATE-022
class ReviewDependencyImages::PrewarmJob < ApplicationJob
queue_as :within_5_minutes
  self.max_attempts = 1
  self.perform_timeout = 300

  def perform(project_id = nil)
    project_ids = project_id ? [ project_id ] : prepared_project_ids
    project_ids.each { |id| prewarm(id) }
  end

  private

  def prepared_project_ids
    TenantContext.with_system_access do
      ReviewDependencyBuild.distinct.pluck(:project_id)
    end
  end

  def prewarm(project_id)
    project = TenantContext.with_system_access { Project.includes(:account).find_by(id: project_id) }
    return unless project

    TenantContext.with(project.account) do
      return unless FeatureFlags.enabled?(:automatic_prepared_review_dependencies, project: project)

      result = ReviewDependencyImages::Prewarm.call(project: project)
      Rails.logger.info(message: "review_dependencies.prewarm", project_id: project.id,
        status: result.status, reason: result.reason, build_id: result.build_id)
    end
  rescue StandardError => error
    Rails.logger.warn(message: "review_dependencies.prewarm_failed",
      project_id: project_id, error_class: error.class.name)
  end
end
