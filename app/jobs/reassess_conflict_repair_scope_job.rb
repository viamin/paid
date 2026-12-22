# frozen_string_literal: true

# Executes bounded artifact-only reassessment; it intentionally does not create
# an AgentRun or enter an agent execution workflow.
# @spec AUTO-MERGE-011
class ReassessConflictRepairScopeJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

  SCOPE_RECOVERY_PROTOCOL = 3
  self.perform_timeout = ConflictRepairs::ReassessScope::TIMEOUT
  around_perform :with_perform_timeout, prepend: true

queue_as :within_5_minutes
  good_job_control_concurrency_with perform_limit: 1, key: -> { "reassess_conflict_repair_scope_#{arguments.first}" }

  def perform(agent_run_id, requested_by_id: nil)
    run = AgentRun.find_by(id: agent_run_id)
    return unless run

    requester = User.find_by(id: requested_by_id)
    authorize_requester!(requester, run)
    return unless ConflictRepairs::ReassessScope.reassessable_producer?(run)

    ConflictRepairs::ReassessScope.call(agent_run: run, requested_by: requester, deadline: @scope_deadline)
  end

  private

  def with_perform_timeout
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    timeout = self.class.perform_timeout.to_f
    raise ArgumentError, "Scope reassessment requires a positive perform timeout" unless timeout.positive?

    @scope_deadline = started + timeout
    # Ruby's default timeout cannot be rescued inside an ordinary adapter.
    Timeout.timeout(timeout) { yield }
  rescue Timeout::Error
    raise if Process.clock_gettime(Process::CLOCK_MONOTONIC) < @scope_deadline

    raise PerformTimeoutError, "#{self.class.name} exceeded perform_timeout of #{timeout}s"
  ensure
    Rails.logger.info(message: "conflict_repairs.scope_job_deadline", job_class: self.class.name,
      job_id:, agent_run_id: arguments.first, process_id: Process.pid, protocol: SCOPE_RECOVERY_PROTOCOL,
      limit_seconds: timeout, elapsed_ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round) if started
  end

  def authorize_requester!(requester, run)
    return if requester && AgentRunPolicy.new(requester, run).retry?

    raise Pundit::NotAuthorizedError, "requester is no longer authorized to reassess this agent run"
  end
end
