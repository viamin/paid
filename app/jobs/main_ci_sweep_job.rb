# frozen_string_literal: true

# @spec MAIN-CI-001 MAIN-CI-007 MAIN-CI-011
class MainCiSweepJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

queue_as :within_5_minutes
  self.perform_timeout = 60

  good_job_control_concurrency_with(enqueue_limit: 1, key: "main_ci_sweep")

  around_enqueue do |job, enqueue|
    next enqueue.call unless job.class.queue_adapter.is_a?(GoodJob::Adapter)

    GoodJob::Job.transaction do
      GoodJob::Job.advisory_lock_key("main_ci_sweep_enqueue", function: "pg_try_advisory_xact_lock") { enqueue.call }
    end
  end

  def perform
    projects = TenantContext.with_system_access do
      Project.active.where("review_settings @> ?::jsonb", { main_ci_recovery: { enabled: true } }.to_json).pluck(:id, :account_id)
    end
    projects.each do |id, account_id|
      account = TenantContext.with_system_access { Account.find(account_id) }
      TenantContext.with(account) { MainCiReconciliationJob.perform_later(id) }
    end
  end
end
