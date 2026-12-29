# frozen_string_literal: true

module AgentRuns
  # @spec EAGER-QUEUE-020
  # Inspect outside the issue lock. Only the verified source may authorize a
  # successor, and only while the same failure still owns the issue.
  class IdleTimeoutRecovery
    SOURCE_KEY = "idle_timeout_recovery_source_id"
    BRANCH_KEY = "idle_timeout_recovery_branch"
    FRESH_READ = { headers: { "Cache-Control" => "no-cache" }.freeze }.freeze

    attr_reader :unavailable

    def initialize(issue:, project:, successor: nil)
      @issue = issue
      @project = project
      @successor = successor
    end

    def verify(source)
      return unless source && admissible?(source)
      return blocked(source, :workspace_present_or_unverified) unless workspace_absent?(source)
      return blocked(source, :repository_identity_unverified) unless repository_verified?
      return blocked(source, :branch_present) unless branch_absent?(source)
      return blocked(source, :pull_request_present) unless pull_requests_absent?(source)

      current = issue.reload.auto_pick_create_pr_admission_hold
      return blocked(source, :source_changed) unless current&.id == source.id && current.updated_at == source.updated_at
      return blocked(source, :admission_changed) if successor && !admissible?(current)

      source
    rescue GithubClient::Error, Faraday::Error, Docker::Error::DockerError, IOError, SystemCallError => error
      Rails.logger.warn(message: "idle_timeout_recovery.inspection_unavailable", issue_id: issue.id,
        project_id: project.id, error_class: error.class.name)
      @unavailable = true
      nil
    end

    def admissible?(source)
      return false unless idle_timeout?(source) && no_recorded_artifacts?(source)
      return false unless authorized_source?(source)
      return false unless project.active? && source.project_id == project.id && issue.project_id == project.id
      return false if project.paused? || issue.paused? || issue.auto_continue_paused?
      return false unless Issues::AutoPickProjectGate.call(project)
      return false unless within_allowance?(source)

      CostBudgets::Check.call(project, read_only: true).fetch(:allowed)
    end

    private

    attr_reader :issue, :project, :successor

    def authorized_source?(source)
      return false if source.external_execution? || source.continuation_request.present?
      return true if source.auto_pick? && source.automatic?

      source.manual? && project.retry_failed_manual_runs? && source.manual_retry_attempt < AgentRun::MAX_MANUAL_RETRY_ATTEMPTS
    end

    def blocked(source, reason)
      Rails.logger.info(message: "idle_timeout_recovery.held", issue_id: issue.id,
        project_id: project.id, agent_run_id: source.id, reason:)
      nil
    end

    def idle_timeout?(source)
      source.status == "timeout" && source.error_message.to_s.start_with?("idle_timeout:") &&
        source.guardrail_violation_type.blank? && source.started_at.present? &&
        source.source_pull_request_number.blank? && !issue.is_pull_request? &&
        source.custom_prompt.blank? && source.tdd_phase.blank? && !source.selected_runner_only? &&
        source.observable_main_agent_work? && source.branch_name.to_s.match?(%r{\Apaid/[a-zA-Z0-9_-]+\z})
    end

    def no_recorded_artifacts?(source)
      source.result_commit_sha.blank? && source.unpublished_result_commit_sha.blank? &&
        source.pull_request_number.blank? && source.pull_request_url.blank? &&
        source.created_issue_number.blank? && !source.container_retained? && source.container_id.blank? &&
        source.workspace_volume_host.present? && ExecutionRunners::WorkspaceStrategy.from_agent_run(source).named_volume?
    end

    def within_allowance?(source)
      cap = project.effective_max_issue_runner_failures
      return false unless cap.to_i.positive? && issue.consecutive_auto_pick_failure_count < cap

      runs = issue.agent_runs
      runs = runs.where.not(id: successor.id) if successor
      return false if runs.where(status: AgentRun::DEDUP_BLOCKING_STATUSES).exists?

      runs = runs.where(created_at: issue.runner_retry_failure_window_reset_at..) if issue.runner_retry_failure_window_reset_at
      return false if runs.where("external_metadata ->> ? IS NOT NULL", SOURCE_KEY).exists?

      implementations = runs.where(goal: "create_pr")
      return false unless implementations.order(created_at: :desc, id: :desc).pick(:id) == source.id

      !prior_work?(implementations.where.not(id: source.id))
    end

    def prior_work?(runs)
      runs.where(status: AgentRun::FAILURE_STATUSES)
        .or(runs.where.not(guardrail_violation_type: nil))
        .or(runs.where("container_retained_until > ?", Time.current))
        .or(runs.where.not(result_commit_sha: nil))
        .or(runs.where.not(unpublished_result_commit_sha: nil))
        .or(runs.where.not(pull_request_number: nil))
        .or(runs.where.not(pull_request_url: nil))
        .or(runs.where.not(created_issue_number: nil)).exists?
    end

    def workspace_absent?(source)
      host = source.workspace_volume_host
      return false unless host == Containers::LOCAL_BACKEND_KEY.to_s

      backend = Containers.backend_for(host)
      return false unless backend.is_a?(Containers::Backends::LocalDocker) && backend.identifier == host

      return false if ContainerPoolEntry.claimed.exists?(agent_run_id: source.id)

      reservation = Containers::RetainFailedWorkspace.summary_for(source)
      return false if reservation && (reservation["host"] != host || reservation["workspace_volume"].blank?)

      volumes = [ ExecutionRunners::LocalDockerRunner.workspace_volume_name_for(source.id), reservation&.fetch("workspace_volume") ]
      volumes.compact.uniq.all? { |volume| volume_absent?(backend, volume, host) }
    end

    def volume_absent?(backend, volume, host)
      backend.get_volume(volume, host:)
      false
    rescue Docker::Error::NotFoundError
      true
    end

    def repository_verified?
      return false unless project.client && project.github_id.present? && !project.upstream_pr_target?

      repository = project.client.repository(project.full_name, **FRESH_READ)
      repository&.id == project.github_id && repository.full_name.to_s.casecmp?(project.full_name)
    end

    def branch_absent?(source)
      path = "heads/#{source.branch_name}"
      refs = project.client.matching_refs(project.full_name, path, **FRESH_READ)
      return false unless refs.is_a?(Array)

      # GitHub returns every ref with the requested prefix.
      refs.all? { |entry| entry.respond_to?(:ref) && entry.ref.to_s.start_with?("refs/#{path}") && entry.ref != "refs/#{path}" }
    end

    def pull_requests_absent?(source)
      head = "#{project.full_name.split('/').first}:#{source.branch_name}"
      prs = project.client.pull_requests(project.full_name, state: "all", head:, **FRESH_READ)
      prs.is_a?(Array) && prs.empty?
    end
  end
end
