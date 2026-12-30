# frozen_string_literal: true

# @spec DEVELOPMENT-ENVIRONMENT-UPDATE-015 DEVELOPMENT-ENVIRONMENT-UPDATE-016
require "json"
require "digest"

Rails.application.eager_load!
raise "Development executor required" unless Rails.env.development?
service = Digest::SHA256.hexdigest(JSON.generate({
  databases: %w[primary cable].map do |name|
    ActiveRecord::Base.configurations.configs_for(env_name: Rails.env, name:).configuration_hash.slice(:adapter, :host, :port, :database, :username)
  end,
  temporal: [ Paid.temporal_address, Paid.temporal_namespace, Paid.poll_task_queue, Paid.agent_task_queue ]
}))
result = ActiveRecord::Base.transaction do
  c = ActiveRecord::Base.connection
  c.execute("SET TRANSACTION READ ONLY")
  c.execute("SET LOCAL statement_timeout='5s'")
  active = TenantContext.with_system_access { AgentRun.where(status: %w[running provisioning]).count }
  unfinished = GoodJob::Job.where(finished_at: nil)
  inactive = GoodJob::Process.inactive.reselect(:id)
  claimed = unfinished.where.not(locked_by_id: nil).where.not(locked_by_id: inactive)
  executing = claimed.or(unfinished.where(id: unfinished.advisory_locked.reselect(:id))).count
  names = c.select_values("SELECT DISTINCT CASE WHEN length(serialized_params->>'job_class') <= 200 THEN serialized_params->>'job_class' END FROM good_jobs WHERE finished_at IS NULL LIMIT 101")
  raise "Queued job inventory exceeds bound" if names.length > 100
  unknown = names.reject do |name|
    klass = name.to_s.match?(/\A[A-Za-z0-9_:]+\z/) && name.safe_constantize
    klass.is_a?(Class) && klass < ActiveJob::Base
  end
  { service_identity: service, deployment_revision: TrustedMeasurements::DeploymentSignal.current,
   active_runs: active, executing_jobs: executing, unknown_jobs: unknown }
end
if ENV.fetch("PAID_EXECUTOR_REPLAY_REQUIRED", "false") == "true"
  require Rails.root.join("lib/paid/dev_executor_workflow_replay")
  Paid::DevExecutorWorkflowReplay.verify_registry!(
    ENV.fetch("PAID_EXECUTOR_PREVIOUS_PATCH_GUARDS"),
    Rails.root.join("config/temporal_patch_guards.yml").read(65_537)
  )
  result[:workflow_replay] = Paid::DevExecutorWorkflowReplay.new.call
end
puts "executor_preflight:" + JSON.generate(result)
