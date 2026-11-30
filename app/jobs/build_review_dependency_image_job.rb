# frozen_string_literal: true

class BuildReviewDependencyImageJob < ApplicationJob
  queue_as :low_priority

  self.max_attempts = 1
  self.perform_timeout = 2730

  def perform(build_id)
    build = ReviewDependencyBuild.find(build_id)
    ReviewDependencyImages::Build.call(build: build)
  end

  private

  def tenant_account
    ReviewDependencyBuild.find(arguments.first).account
  end
end
