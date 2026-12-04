# frozen_string_literal: true

require "json"
require "digest"
mode = ARGV.fetch(0, "preview")
raise ArgumentError, "Expected preview or apply" unless %w[preview apply].include?(mode)
account = TenantContext.with_system_access { Account.find(3) }
result = TenantContext.with(account) do
  job = GoodJob::Job.where(job_class: "ProcessRunQueueJob", queue_name: "default", performed_at: nil, finished_at: nil, locked_by_id: nil)
    .where("scheduled_at <= ?", Time.current).order(:scheduled_at).first
  if job.nil?
    { status: "no_queued_dispatcher", at: Time.current.utc }
  elsif mode == "preview"
    { status: "preview", at: Time.current.utc, id: job.id, active_job_id: job.active_job_id, priority: job.priority, due: job.scheduled_at }
  else
    receipt = { status: "lock_unavailable", id: job.id, at: Time.current.utc }
    job.advisory_lock do
      job.with_lock do
        unless job.job_class == "ProcessRunQueueJob" && job.queue_name == "default" && job.performed_at.nil? && job.finished_at.nil? && job.locked_by_id.nil? && job.scheduled_at <= Time.current && job.priority == 0
          receipt = { status: "state_changed", id: job.id, at: Time.current.utc }
          next
        end
        before = job.attributes.deep_dup
        payload = job.serialized_params.deep_dup
        raise "Unexpected dispatcher payload" unless payload["job_class"] == "ProcessRunQueueJob" && payload["arguments"] == [] && payload["priority"].to_i == 0
        job.update!(priority: -10, serialized_params: payload.merge("priority" => -10))
        after = job.reload.attributes
        preserved = before.except("priority", "serialized_params", "updated_at") == after.except("priority", "serialized_params", "updated_at") &&
          payload.except("priority") == job.serialized_params.except("priority")
        raise "Dispatcher identity or execution state changed" unless preserved
        receipt = { status: "priority_updated", id: job.id, active_job_id: job.active_job_id, before: 0, after: -10,
          schedule: job.scheduled_at, state_preserved: preserved, arguments_sha256: Digest::SHA256.hexdigest(JSON.generate(payload["arguments"])), at: Time.current.utc }
      end
    end
    receipt
  end
end
puts JSON.pretty_generate(result)
