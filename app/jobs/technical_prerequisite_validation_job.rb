# frozen_string_literal: true

class TechnicalPrerequisiteValidationJob < ApplicationJob
queue_as :within_5_minutes
  self.perform_timeout = 20.minutes
  self.enqueue_after_transaction_commit = false

  discard_on ActiveRecord::RecordNotFound

  # @spec PARTIAL-CLOSEOUT-032 PARTIAL-CLOSEOUT-042 PARTIAL-CLOSEOUT-050 PARTIAL-CLOSEOUT-067
  def perform(agent_run_id, dispatch_id = nil)
    agent_run = AgentRun.find(agent_run_id)
    start_result = start!(agent_run, dispatch_id:)
    return handoff_terminal_validation(agent_run) unless start_result == :started

    result = TechnicalPrerequisites::ValidateExecution.call(
      agent_run:, native_command: recipe(agent_run).fetch("command"), **native_execution_options(agent_run)
    )
    finish!(agent_run, result)
  rescue ActiveRecord::RecordNotFound
    # The run was removed before the validation started; there is nothing to
    # record and nothing to retry.
    raise
  rescue StandardError => error
    # Job boundary: record the terminal failure on the run, then let the error
    # surface so the platform can alert on it (the same contract as
    # PreviewSessions::ProvisionJob).
    fail!(agent_run, error)
  end

  private

  # @spec PARTIAL-CLOSEOUT-059
  def native_execution_options(agent_run)
    limit = recipe(agent_run).fetch("native_timeout_seconds", PreCommitRequirement::DEFAULT_NATIVE_TIMEOUT_SECONDS)
    limit.eql?(PreCommitRequirement::DEFAULT_NATIVE_TIMEOUT_SECONDS) ? {} : { native_timeout_seconds: limit }
  end

  # The scheduler reserves the run; this worker consumes that dispatch once.
  def start!(agent_run, dispatch_id:)
    agent_run.with_lock do
      queued = agent_run.status == "queued"
      return :terminal unless queued || TechnicalPrerequisites::ExecutionAdmission.claimable?(agent_run:, dispatch_id:)

      pause_message = paused_performance_measurement_message(agent_run)
      if pause_message
        agent_run.update!(status: "failed", completed_at: Time.current, error_message: pause_message)
        return :paused
      end

      unless authorization_current?(agent_run)
        agent_run.update!(status: "failed", completed_at: Time.current, error_message: authorization_error_message)
        return :authorization_required
      end

      if queued
        TechnicalPrerequisites::ExecutionAdmission.wake_queue(agent_run:)
        return :deferred
      end

      return :terminal unless TechnicalPrerequisites::ExecutionAdmission.claim(agent_run:, dispatch_id:)
    end
    :started
  end

  def paused_performance_measurement_message(agent_run)
    return unless recipe(agent_run)["performance_measurement"].present?

    TechnicalPrerequisites.scheduler_pause_message(agent_run.project)
  end

  def authorization_current?(agent_run)
    return false unless project_operator_authorized?(agent_run)

    identifier = recipe(agent_run)["technical_authorization_id"]
    identifier.blank? || TechnicalPrerequisites::Authorization.granted?(issue: agent_run.issue, identifier:)
  end

  def project_operator_authorized?(agent_run)
    return true unless recipe(agent_run)["source_kind"].in?(%w[project_revision local_snapshot])
    return false unless agent_run.synthetic? && agent_run.goal == AgentRun::TECHNICAL_PREREQUISITE_VALIDATION_GOAL
    return false unless recipe(agent_run)["source_run_id"].nil? && agent_run.issue&.project_id == agent_run.project_id

    operator = agent_run.initiating_user
    operator.present? && ProjectPolicy.new(operator, agent_run.project).update?
  end

  def authorization_error_message
    "Human authorization changed or expired; authorize the current technical validation inputs before retrying."
  end

  def finish!(agent_run, result)
    audit_issue = nil
    agent_run.with_lock do
      agent_run.reload
      return if agent_run.finished?

      status = result.status == "completed" ? "completed" : "failed"
      agent_run.update!(status:, completed_at: Time.current, error_message: terminal_message(result))
      audit_issue = agent_run.issue if result.status != "cancelled"
    end
    # Scheduled outside the run lock: audit admission takes the issue lock and
    # creates continuation/agent-run rows, so a scheduling failure here must
    # not roll back the terminal status of the finished measurement run.
    PartialCloseouts::AutoAudit.call(issue: audit_issue) if audit_issue
  end

  def handoff_terminal_validation(agent_run)
    return unless agent_run.finished?
    return if agent_run.status == "cancelled" || agent_run.issue.nil?

    PartialCloseouts::AutoAudit.call(issue: agent_run.issue)
  end

  def fail!(agent_run, error)
    audit_issue = nil
    agent_run&.with_lock do
      agent_run.reload
      next if agent_run.finished?

      agent_run.update!(status: "failed", completed_at: Time.current, error_message: error.message)
      audit_issue = agent_run.issue
    end
    PartialCloseouts::AutoAudit.call(issue: audit_issue) if audit_issue
    raise error
  end

  def recipe(agent_run)
    agent_run.external_metadata.fetch(TechnicalPrerequisites::RECIPE_KEY)
  end

  def terminal_message(result)
    return if result.success?

    result.evidence["error"] || result.setup_action || "Validation command exited non-zero."
  end
end
