# frozen_string_literal: true

namespace :delivery_telemetry do
  desc "Print PR delivery timing for PROJECT_ID as JSON. Optional DAYS defaults to 14."
  task pull_requests: :environment do
    project = TenantContext.with_system_access { Project.includes(:account).find(ENV.fetch("PROJECT_ID")) }
    days = Integer(ENV.fetch("DAYS", "14"), 10)
    abort "DAYS must be between 1 and 90" unless days.in?(1..90)

    TenantContext.with(project.account) do
      puts JSON.pretty_generate(DeliveryTelemetry::PullRequestReport.call(project:, since: days.days.ago).as_json)
    end
  end
end
