# frozen_string_literal: true

module Runners
  # Scheduled job that proactively refreshes upstream quota snapshots for all
  # users. Runs every 15 minutes so the /runners page shows reasonably fresh
  # quota data without requiring auto-weight to be enabled. Weight adjustment
  # is a separate concern handled by RunnerQuotaBalanceJob (auto-weight users
  # only).
  #
  # Select by refresh eligibility rather than auth type so API-key-only users
  # receive monthly-budget quota updates too.
  class RefreshQuotaSnapshotsJob < ApplicationJob
    include GoodJob::ActiveJobExtensions::Concurrency

queue_as :within_30_seconds

    good_job_control_concurrency_with(
      total_limit: 1,
      enqueue_limit: 1,
      key: -> { "runners_refresh_quota_snapshots" }
    )

    def perform
      User.joins(:runners)
        .merge(Runner.kept_only.for_agent_runs)
        .distinct
        .find_each do |user|
          Runners::RefreshQuotaSnapshots.call(user: user)
        end
    end
  end
end
