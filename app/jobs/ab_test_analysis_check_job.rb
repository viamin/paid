# frozen_string_literal: true

# Cron job that enqueues analysis for each running A/B test with sufficient samples.
class AbTestAnalysisCheckJob < ApplicationJob
queue_as :within_1_hour

  def perform
    AbTest.running.find_each do |ab_test|
      next unless ab_test.sufficient_samples?

      AbTestAnalysisJob.perform_later(ab_test.id)
    end
  end
end
