# frozen_string_literal: true

class RunCollectorsJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency

queue_as :within_5_minutes
  self.notification_subsystem = "knowledge"

  # Backstop against a collector run hanging indefinitely on container/git/network
  # I/O. A full run executes all collectors serially, so allow enough time for a
  # large repository while still guaranteeing the job cannot hang forever.
  # @spec KNOWLEDGE-001
  self.perform_timeout = 45.minutes.to_i

  discard_on ActiveRecord::RecordNotFound
  retry_on Knowledge::ArtifactStore::LockUnavailable, wait: :polynomially_longer, attempts: 5 do |job, error|
    job.mark_terminal_collection_failure
    job.notify_terminal_failure(error)
    raise error
  end
  # @spec KNOWLEDGE-016
  # Separate declarations per failure class: ActiveJob keys the per-retry_on
  # execution counter on the declared exception list, so merging classes would
  # silently reset the counter and keep exhausted policies retrying.
  retry_on Knowledge::ContainerizedRunner::CloneError, wait: :polynomially_longer, attempts: 5 do |job, error|
    job.mark_terminal_collection_failure
    job.notify_terminal_failure(error)
    raise error
  end
  # A retained collector lease can live for ten minutes after worker loss. Five
  # minute retries give a replacement attempt time to acquire that lease before
  # the bounded retry policy can terminally fail the collection.
  # @spec KNOWLEDGE-017 KNOWLEDGE-019
  retry_on Knowledge::ContainerizedRunner::ProvisionError, wait: 5.minutes, attempts: 5 do |job, error|
    job.mark_terminal_collection_failure
    job.notify_terminal_failure(error)
    raise error
  end
  # @spec KNOWLEDGE-016
  retry_on Knowledge::ContainerizedRunner::CloneTimeoutError, wait: :polynomially_longer, attempts: 5 do |job, error|
    job.mark_terminal_collection_failure
    job.notify_terminal_failure(error)
    raise error
  end
  # @spec KNOWLEDGE-015
  retry_on ActiveRecord::ConnectionNotEstablished, wait: :polynomially_longer, attempts: 5 do |job, error|
    job.mark_terminal_collection_failure
    job.notify_terminal_failure(error)
    raise error
  end

  # Prevent duplicate enqueues for the same project+SHA when staleness detection
  # polls frequently and the prior job hasn't started yet.
  good_job_control_concurrency_with(
    total_limit: 1,
    enqueue_limit: 1,
    key: -> { "run_collectors_#{arguments[0]}_#{arguments[1]}" }
  )

  def notification_project_id
    arguments.first
  end

  # The collector implementation is Paid control-plane code even though it
  # runs against an external repository. Keep that repository as incident
  # evidence while routing platform failures through the account's explicit
  # platform destination.
  # @spec EXCEPTION-NOTIFY-006
  def exception_notification_context
    { platform_defect_route: "knowledge_collection" }
  end

  # retry_on intercepts transient failures before ApplicationJob's rescue_from
  # handler, so exhaustion must set the terminal status and report explicitly.
  # Best-effort by contract: the database may still be unreachable when retries
  # are exhausted, and a failed lookup or status write here must never mask the
  # original collection error or skip its terminal notification — log the
  # secondary failure and let the exhaustion block notify and re-raise.
  # @spec KNOWLEDGE-001 KNOWLEDGE-015 EXCEPTION-NOTIFY-003
  def mark_terminal_collection_failure
    TenantContext.with_system_access do
      mark_knowledge_collection_failed(Project.find_by(id: notification_project_id))
    end
  rescue StandardError => status_error
    Rails.logger.error(
      message: "knowledge.job_terminal_status_update_failed",
      project_id: notification_project_id,
      error: status_error.message
    )
  end

  def perform(project_id, commit_sha, branch: "main", committed_at: nil, collector_type: nil, collector_cursor: nil)
    project = Project.find(project_id)
    project.update!(knowledge_status: "collecting") unless project.knowledge_status == "collecting"

    runner_options = collector_type ? {
      options: { collector_types: [ collector_type ], partial_collection: true, resume_interrupted: true,
        collector_cursor: collector_cursor }
    } : {}
    result = if Knowledge::ContainerizedRunner.available?
      Knowledge::ContainerizedRunner.call(
        project: project,
        commit_sha: commit_sha,
        branch: branch,
        committed_at: committed_at,
        **runner_options
      )
    else
      Knowledge::CollectorRunner.call(
        project: project,
        commit_sha: commit_sha,
        branch: branch,
        committed_at: committed_at,
        **runner_options
      )
    end

    update_knowledge_status(project, result) unless collector_type
    result
  rescue ActiveRecord::RecordNotFound
    raise # Re-raise so discard_on can handle it above the StandardError rescue
  rescue Knowledge::ArtifactStore::LockUnavailable
    raise # Keep the project collecting while retry_on schedules a new attempt.
  rescue Knowledge::ContainerizedRunner::CloneError, Knowledge::ContainerizedRunner::ProvisionError
    raise # Keep the project collecting while retry_on schedules a new attempt.
  rescue Knowledge::ContainerizedRunner::CloneTimeoutError
    raise # Keep the project collecting while retry_on schedules a new attempt.
  rescue ActiveRecord::ConnectionNotEstablished
    raise # Keep the project collecting while retry_on schedules a new attempt.
  rescue StandardError
    mark_knowledge_collection_failed(project)
    raise
  end

  private

  def mark_knowledge_collection_failed(project)
    project&.update(knowledge_status: "failed") unless project&.knowledge_status == "failed"
    KnowledgeArtifact.bust_artifact_counts_cache(project.id) if project
  rescue StandardError => update_error
    Rails.logger.error(
      message: "knowledge.job_status_update_failed",
      project_id: project&.id,
      error: update_error.message
    )
  end

  def update_knowledge_status(project, result)
    statuses = Array(result&.dig(:results)).map { |r| r[:status] }
    terminal = false
    if statuses.empty?
      project.update!(knowledge_status: "failed")
      terminal = true
    elsif statuses.any? { |s| s == "failed" }
      project.update!(knowledge_status: "failed")
      terminal = true
    elsif statuses.all? { |s| s == "completed" || s == "skipped" }
      project.update!(knowledge_status: "ready")
      terminal = true
    elsif statuses.any? { |s| s == "in_progress" }
      project.update!(knowledge_status: "collecting") unless project.knowledge_status == "collecting"
    else
      Rails.logger.warn(
        message: "knowledge.unhandled_statuses",
        project_id: project.id,
        statuses: statuses
      )
    end
    KnowledgeArtifact.bust_artifact_counts_cache(project.id) if terminal
  rescue StandardError => e
    Rails.logger.error(message: "knowledge.status_update_failed", project_id: project.id, error: e.message)
    raise
  end
end
