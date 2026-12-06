# frozen_string_literal: true

# Prepares the review dependency environment when the project adopts a new
# base or dependency identity.
#
# The prewarm is proactive and separate from the development-environment
# update: it never defers that update's completion, and it only becomes
# visible pending preparation work.
# @spec DEVELOPMENT-ENVIRONMENT-UPDATE-022
class ReviewDependencyImages::PrewarmJob < ApplicationJob
  queue_as :maintenance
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
    project = Project.find_by(id: project_id)
    return unless project
    return unless FeatureFlags.enabled?(:automatic_prepared_review_dependencies, project: project)
    return unless FeatureFlags.enabled?(:prepared_review_dependency_builds, project: project)
    return unless FeatureFlags.enabled?(:central_execution_admission, project: project)

    TenantContext.with(project.account) do
      ReviewDependencyImages::Prewarm.call(project: project)
    end
  rescue StandardError => error
    Rails.logger.warn(message: "review_dependencies.prewarm_failed",
      project_id: project_id, error_class: error.class.name)
  end
end
