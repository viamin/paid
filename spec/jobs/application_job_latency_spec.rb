# frozen_string_literal: true

require "rails_helper"

# @spec RAILS-CONTROL-PLANE-049
RSpec.describe ApplicationJob do
  it "records the actual wait from scheduled time without logging arguments" do
    job = DashboardBroadcastJob.new(123)
    job.scheduled_at = 9.seconds.ago
    allow(Rails.logger).to receive(:info)
    allow(job).to receive(:perform)

    job.perform_now

    expect(Rails.logger).to have_received(:info).with(
      hash_including(message: "jobs.queue_latency", queue: "within_5_seconds",
        job_id: job.job_id, target_seconds: 5, breached: true)
    )
  end

  it "does not count an intentional future schedule as a negative delay" do
    job = DashboardBroadcastJob.new(123)
    job.scheduled_at = 1.hour.from_now
    allow(Rails.logger).to receive(:info)
    allow(job).to receive(:perform)

    job.perform_now

    expect(Rails.logger).to have_received(:info).with(
      hash_including(message: "jobs.queue_latency", latency_seconds: 0, breached: false)
    )
  end
end
