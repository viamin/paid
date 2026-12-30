# frozen_string_literal: true

module AgentRuns
  # @spec EAGER-QUEUE-020
  # External inventory is read outside the issue lock; admission and dequeue
  # revalidate the same producer. The metadata keys retain existing allowances.
  class ProducedWorkRecovery
    SOURCE_KEY = "idle_timeout_recovery_source_id"
    BRANCH_KEY = "idle_timeout_recovery_branch"
    FRESH_READ = { headers: { "Cache-Control" => "no-cache" }.freeze }.freeze

    attr_reader :unavailable, :reason, :evidence

    def self.artifacts_for(source)
      source.attributes.slice("branch_name", "base_commit_sha", "result_commit_sha", "unpublished_result_commit_sha",
        "pull_request_number", "pull_request_url", "created_issue_number", "container_id").merge(
          "host" => source.workspace_volume_host,
          "retention" => Containers::RetainFailedWorkspace.summary_for(source))
    end

    def initialize(issue:, project:, successor: nil)
      @issue = issue
      @project = project
      @successor = successor
      @evidence = {}
    end

    def verify(source)
      return unless source

      @evidence = self.class.artifacts_for(source)
      return unless admissible?(source)
      @evidence["inspection_stage"] = "owning_workspace"
      return blocked(:workspace_present) unless workspace_absent?(source)
      @evidence["inspection_stage"] = "repository_identity"
      return blocked(:repository_identity_unverified, unavailable: true) unless repository_verified?

      @evidence["inspection_stage"] = "remote_branch"
      branch_absent = branch_absent?(source)
      return blocked(:inventory_unavailable, unavailable: true) if unavailable
      @evidence["inspection_stage"] = "branch_pull_requests"
      return blocked(:pull_request_present) unless pull_requests_absent?(source)
      return blocked(:branch_present) unless branch_absent

      current = issue.reload.auto_pick_create_pr_admission_hold
      return blocked(:source_changed) unless current&.id == source.id && current.updated_at == source.updated_at
      return unless admissible?(current)

      @reason = :artifacts_absent
      source
    rescue GithubClient::Error, Faraday::Error, Docker::Error::DockerError, IOError, SystemCallError,
      Containers::Backends::Resolver::UnknownBackendError => error
      @evidence["inventory_error"] = error.class.name
      Rails.logger.warn(message: "produced_work_recovery.inspection_unavailable", issue_id: issue.id,
        project_id: project.id, source_run_id: source.id, error_class: error.class.name)
      blocked(:inventory_unavailable, unavailable: true)
    end

    def admissible?(source)
      @reason = admission_refusal(source)
      reason.nil?
    end

    private

    attr_reader :issue, :project, :successor

    def admission_refusal(source)
      return :rate_limit_recovery_owned if source.recoverable_rate_limited?
      return :recorded_work unless no_recorded_artifacts?(source)
      return :execution_budget_exhausted if source.guardrail_violation_type.present? || source.status == "token_budget_exceeded"
      return :unsupported_source unless supported_source?(source)
      return :authorization_unavailable unless authorized_source?(source)
      return :project_unavailable unless project.active? && source.project_id == project.id && issue.project_id == project.id
      return :paused if project.paused? || issue.paused? || issue.auto_continue_paused?
      return :project_gate unless Issues::AutoPickProjectGate.call(project)
      return :cost_budget_exhausted unless CostBudgets::Check.call(project, read_only: true).fetch(:allowed)

      allowance_refusal(source)
    end

    def authorized_source?(source)
      return false if source.external_execution? || source.continuation_request.present?
      return true if source.auto_pick? && source.automatic?

      source.manual? && project.retry_failed_manual_runs? && source.manual_retry_attempt < AgentRun::MAX_MANUAL_RETRY_ATTEMPTS
    end

    def blocked(reason, unavailable: false)
      @reason = unavailable ? :inventory_unavailable : reason unless @unavailable
      @unavailable ||= unavailable
      nil
    end

    def supported_source?(source)
      failure = source.status.in?(%w[failed auth_expired]) ||
        (source.status == "timeout" && source.error_message.to_s.start_with?("idle_timeout:"))
      failure && source.started_at.present? && source.completed_at.present? &&
        source.source_pull_request_number.blank? && !issue.is_pull_request? &&
        source.custom_prompt.blank? && source.tdd_phase.blank? && !source.selected_runner_only? &&
        source.observable_main_agent_work? && source.branch_name.to_s.match?(%r{\Apaid/[a-zA-Z0-9_-]+\z})
    end

    def no_recorded_artifacts?(source)
      source.result_commit_sha.blank? && source.unpublished_result_commit_sha.blank? &&
        source.pull_request_number.blank? && source.pull_request_url.blank? && source.created_issue_number.blank?
    end

    def allowance_refusal(source)
      cap = project.effective_max_issue_runner_failures
      return :retry_budget_exhausted unless cap.to_i.positive? && issue.consecutive_auto_pick_failure_count < cap

      runs = issue.agent_runs
      runs = runs.where.not(id: successor.id) if successor
      owner = runs.where(status: AgentRun::DEDUP_BLOCKING_STATUSES).first
      return owned(:active_owner, owner) if owner

      runs = runs.where(created_at: issue.runner_retry_failure_window_reset_at..) if issue.runner_retry_failure_window_reset_at
      return :recovery_allowance_exhausted if runs.where("external_metadata ->> ? IS NOT NULL", SOURCE_KEY).exists?

      implementations = runs.where(goal: "create_pr")
      latest = implementations.order(created_at: :desc, id: :desc).first
      return owned(:newer_owner, latest) unless latest&.id == source.id

      prior = prior_producer(implementations.where.not(id: source.id))
      return owned(:prior_producer, prior) if prior
      return :retry_backoff if issue.auto_pick_retry_backoff_active?(completed_at: source.completed_at)

      nil
    end

    def owned(reason, owner)
      @evidence["owner_run_id"] = owner&.id
      @evidence["owner_artifacts"] = self.class.artifacts_for(owner) if owner
      reason
    end

    def prior_producer(runs)
      runs.find_each.find do |run|
        run.guardrail_violation_type.present? || !no_recorded_artifacts?(run) || run.container_retained? ||
          (run.status.in?(AgentRun::FAILURE_STATUSES) && run.implementation_work_produced?)
      end
    end

    def workspace_absent?(source)
      host = source.workspace_volume_host
      unless host.present? && ExecutionRunners::WorkspaceStrategy.from_agent_run(source).named_volume?
        return blocked(:inventory_unavailable, unavailable: true)
      end

      backend = Containers.backend_for(host)
      unless backend.identifier == host &&
          (backend.is_a?(Containers::Backends::LocalDocker) || backend.is_a?(Containers::Backends::RemoteDocker))
        return blocked(:inventory_unavailable, unavailable: true)
      end
      return false unless container_absent?(backend, source)
      return false if ContainerPoolEntry.claimed.exists?(agent_run_id: source.id)

      reservation = Containers::RetainFailedWorkspace.summary_for(source)
      if reservation && (reservation["host"] != host || reservation["workspace_volume"].blank?)
        return blocked(:inventory_unavailable, unavailable: true)
      end

      volumes = [ ExecutionRunners::LocalDockerRunner.workspace_volume_name_for(source.id), reservation&.fetch("workspace_volume") ]
      @evidence["workspaces"] = volumes.compact.uniq.to_h { |volume| [ volume, volume_status(backend, volume, host) ] }
      @evidence["workspaces"].values.all?("absent")
    end

    def container_absent?(backend, source)
      return true if source.container_id.blank?

      backend.get_container(source.container_id)
      @evidence["container"] = "present"
      false
    rescue Docker::Error::NotFoundError
      @evidence["container"] = "absent"
      true
    end

    def volume_status(backend, volume, host)
      backend.get_volume(volume, host:)
      "present"
    rescue Docker::Error::NotFoundError
      "absent"
    end

    def repository_verified?
      return false unless project.client && project.github_id.present? && !project.upstream_pr_target?

      repository = project.client.repository(project.full_name, **FRESH_READ)
      valid = repository&.id == project.github_id && repository.full_name.to_s.casecmp?(project.full_name)
      @evidence["repository_id"] = project.github_id if valid
      valid
    end

    def branch_absent?(source)
      path = "heads/#{source.branch_name}"
      refs = project.client.matching_refs(project.full_name, path, **FRESH_READ)
      unless refs.is_a?(Array) && refs.all? { |entry| entry.respond_to?(:ref) && entry.ref.to_s.start_with?("refs/#{path}") }
        return blocked(:inventory_unavailable, unavailable: true)
      end

      matching = refs.find { |entry| entry.ref == "refs/#{path}" }
      @evidence["remote_branch"] = matching ? "present" : "absent"
      @evidence["remote_head_sha"] = matching.object.sha if matching&.respond_to?(:object)
      matching.nil?
    end

    def pull_requests_absent?(source)
      head = "#{project.full_name.split('/').first}:#{source.branch_name}"
      prs = project.client.pull_requests(project.full_name, state: "all", head:, **FRESH_READ)
      unless prs.is_a?(Array) && prs.all? { |pr| matching_pull_request?(pr, source) }
        return blocked(:inventory_unavailable, unavailable: true)
      end

      @evidence["pull_requests"] = prs.map { |pr| { "number" => pr.number, "head_sha" => pr.head.sha, "url" => pr.html_url } }
      prs.empty?
    end

    def matching_pull_request?(pr, source)
      pr.respond_to?(:head) && pr.respond_to?(:base) && pr.head&.ref == source.branch_name &&
        pr.head.repo&.id == project.github_id && pr.base&.repo&.id == project.github_id
    end
  end
end
