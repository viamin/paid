# frozen_string_literal: true

class BuildReviewDependencyImageJob < ApplicationJob
queue_as :within_5_minutes

  self.max_attempts = 1
  self.perform_timeout = 2730

  def perform(build_id, reservation_id = nil, generation = nil)
    build = ReviewDependencyBuild.find(build_id)
    if reservation_id
      permit = ExecutionAdmission::ImagePermit.for_delivery(build: build,
        reservation_id: reservation_id, generation: generation, job_id: job_id)
      return unless permit

      ReviewDependencyImages::Build.call(build: build, execution_permit: permit)
    elsif !build.execution_reservations.exists?
      ReviewDependencyImages::Build.call(build: build)
    end
  end

  private

  def tenant_account
    ReviewDependencyBuild.find(arguments.first).account
  end
end
