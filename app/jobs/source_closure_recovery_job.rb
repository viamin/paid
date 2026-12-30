# frozen_string_literal: true

# Starts only deferred post-processing; it never re-enters coding.
# @spec PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-061 PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-073
class SourceClosureRecoveryJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

queue_as :within_30_seconds
  good_job_control_concurrency_with perform_limit: 1,
    key: -> { "source_closure_recovery_#{arguments.first}" }

  # @spec AGENT-RETRY-020
  # Older automatic deliveries have no marker. Treat them conservatively
  # as owners, but ignore jobs for a superseded schedule or a manual request.
  def self.pending_for?(run_id, marker)
    GoodJob::Job.where(job_class: name, finished_at: nil)
      .where("serialized_params -> 'arguments' ->> 0 = ?", run_id.to_s)
      .where("serialized_params -> 'arguments' -> 1 ->> 'operator_id' IS NULL")
      .where("COALESCE(serialized_params -> 'arguments' -> 1 ->> 'expected_retry_at', ?) = ?", marker, marker)
      .exists?
  end


  def self.workflow_status(run_id, attempt)
    handle = Paid.temporal_client.workflow_handle("source-closure-recovery-#{run_id}-#{attempt}")
    handle.describe(rpc_options: Temporalio::Client::RPCOptions.new(timeout: 5, override_retry: false)).status
  end


  def perform(agent_run_id, operator_id: nil, expected_retry_at: nil, observed_revision: nil)
    agent_run = AgentRun.find_by(id: agent_run_id)
    return unless agent_run&.waiting_recovery?
    return if expected_retry_at && agent_run.reconciliation.dig(PartialCloseouts::SourceClosureRecovery::KEY, "next_retry_at") != expected_retry_at

    operator = User.find_by(id: operator_id) if operator_id
    previous_attempt = agent_run.reconciliation.dig("source_closure_recovery", "recovery_attempt").to_i
    return if prior_execution_active?(agent_run, attempt: previous_attempt, operator_id:, expected_retry_at:, observed_revision:)

    claim_acquired = PartialCloseouts::SourceClosureRecovery.claim!(agent_run: agent_run,
      expected_recovery_attempt: previous_attempt, expected_retry_at:, operator_revision: operator_id ? { sha: observed_revision } : nil,
      **operator_argument(operator_id, operator))
    return unless claim_acquired

    recovery_attempt = agent_run.reload.reconciliation.dig("source_closure_recovery", "recovery_attempt")
    recovery = agent_run.reconciliation.fetch("source_closure_recovery")
    # An operator-selected revision becomes the expected publication head; the
    # run's own result commit stays authoritative.
    publication_revision = recovery["publication_commit_sha"]
    workflow_input = {
      agent_run_id: agent_run.id, project_id: agent_run.project_id,
      recovery_attempt: recovery_attempt, goal: agent_run.goal,
      commit_sha: publication_revision || recovery["commit_sha"],
      operator_authorized: operator_id.present?
    }
    workflow_input[:publication_commit_sha] = publication_revision if publication_revision.present?
    workflow_start_attempted = true
    Paid.temporal_client.start_workflow(Workflows::SourceClosureRecoveryWorkflow,
      workflow_input,
      id: "source-closure-recovery-#{agent_run.id}-#{recovery_attempt}", task_queue: Paid.agent_task_queue,
      execution_timeout: Workflows::SourceClosureRecoveryWorkflow::EXECUTION_TIMEOUT)
  rescue Temporalio::Error::WorkflowAlreadyStartedError
    # A replayed job observes the already-running recovery workflow.
  rescue StandardError
    PartialCloseouts::SourceClosureRecovery.release_resumption!(agent_run:, expected_retry_at:) if agent_run && expected_retry_at && !claim_acquired
    if claim_acquired
      recovery_attempt ||= agent_run.reconciliation.dig("source_closure_recovery", "recovery_attempt")
      PartialCloseouts::SourceClosureRecovery.release_claim!(agent_run: agent_run, attempts: recovery_attempt) if recovery_attempt
    end
    enqueue_retry(agent_run_id) if workflow_start_attempted && operator_id.nil?
    raise
  end

  private

  def operator_argument(operator_id, operator)
    operator_id ? { operator: } : {}
  end

  def prior_execution_active?(agent_run, attempt:, operator_id:, expected_retry_at:, observed_revision:)
    return false unless attempt.positive?

    status = self.class.workflow_status(agent_run.id, attempt)
    return false if terminal_workflow_status?(status)

    waiting_for_predecessor = operator_id.nil? && agent_run.reconciliation.dig(
      PartialCloseouts::SourceClosureRecovery::KEY, "next_retry_at"
    ).present?
    if waiting_for_predecessor || status != Temporalio::Client::WorkflowExecutionStatus::RUNNING
      enqueue_retry(agent_run.id, operator_id:, expected_retry_at:, observed_revision:)
    end
    true
  rescue Temporalio::Error::RPCError => error
    return false if error.code == Temporalio::Error::RPCError::Code::NOT_FOUND

    enqueue_retry(agent_run.id, operator_id:, expected_retry_at:, observed_revision:)
    Rails.logger.warn(message: "source_closure_recovery.status_unavailable", agent_run_id: agent_run.id, code: error.code)
    true
  end

  def terminal_workflow_status?(status)
    statuses = Temporalio::Client::WorkflowExecutionStatus
    [ statuses::COMPLETED, statuses::FAILED, statuses::CANCELED, statuses::TERMINATED, statuses::TIMED_OUT ].include?(status)
  end

  def enqueue_retry(agent_run_id, operator_id: nil, expected_retry_at: nil, observed_revision: nil)
    options = { operator_id:, expected_retry_at:, observed_revision: }.compact
    job = self.class.set(wait: PartialCloseouts::SourceClosureRecovery::RETRY_DELAY)
      .perform_later(agent_run_id, **options)
    if expected_retry_at && (!job || !job.successfully_enqueued?)
      raise ActiveJob::EnqueueError, "Source-closure resumption deferral could not be queued"
    end
  end
end
