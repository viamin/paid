# frozen_string_literal: true

module Activities
  class CreateAgentRunActivity < BaseActivity
    activity_name "CreateAgentRun"

    NON_CONTAINER_GOALS = %w[enhance_issue analyze_issue].freeze

    def execute(input)
      agent_run_id = input[:agent_run_id]

      if agent_run_id
        return resume_queued_run(agent_run_id)
      end

      project_id = input[:project_id]
      issue_id = input[:issue_id]
      custom_prompt = input[:custom_prompt]
      provider_id = input[:runner_id]
      goal = input[:goal]
      focus = input[:focus] || "general"
      source_pull_request_number = input[:source_pull_request_number]
      count_toward_draft_review_round = input.fetch(:count_toward_draft_review_round, false)
      expected_draft_review_count = input[:expected_draft_review_count]
      manual_marketplace_entry_ids = input[:marketplace_entry_ids]
      plan_docs = normalize_plan_docs(input[:plan_docs])

      project = Project.find(project_id)
      goal ||= project.account.tenant_setting&.default_goal || "create_pr"
      issue = issue_id ? Issue.find(issue_id) : nil
      reject_create_pr_awaiting_input!(issue, goal)
      custom_prompt = build_lid_planning_prompt(project: project, custom_prompt: custom_prompt, plan_docs: plan_docs, goal: goal)
      ensure_trusted_issue_for_non_container_goal!(issue, goal)
      user_settings = resolve_user_settings(project)
      runner_selection_options = {
        project: project,
        issue: issue,
        goal: goal,
        requested_agent_type: input[:agent_type],
        requested_runner_id: input[:runner_id],
        respect_requested: input.key?(:agent_type) || input.key?(:runner_id)
      }
      provider_id, agent_type = resolve_and_validate_runner_selection!(**runner_selection_options)

      # Resolve the create_pr issue template version when no custom prompt is
      # provided. The queued run records the chosen PromptVersion for audit,
      # but leaves custom_prompt blank so runner-time PromptAssembly can build
      # the issue prompt with provenance.
      prompt_version = nil
      service_environment_prompt_blocks = []
      if goal == "create_pr" && custom_prompt.blank? && issue.present? && issue.trusted?
        prompt_version = Prompts::Resolve.call(slug: "coding.issue_implementation", project: project)
        if prompt_version
          service_environment = Prompts::BuildForIssue.service_environment_section_render_for(project: project)
          service_environment_prompt_blocks = service_environment.prompt_blocks
        end
      end

      scope_result = analyze_scope(issue)

      attrs = {
        project: project,
        issue: issue,
        initiating_user_id: input[:initiating_user_id],
        runner_id: provider_id,
        agent_type: agent_type,
        goal: goal,
        custom_prompt: custom_prompt,
        source_pull_request_number: source_pull_request_number,
        count_toward_draft_review_round: count_toward_draft_review_round,
        expected_draft_review_count: expected_draft_review_count,
        focus: focus,
        # @spec REVIEW-DEPTH-006 — snapshot the project's effective
        # review_depth preset at creation time so later project changes
        # cannot retroactively alter the run's review behavior.
        review_depth_snapshot: project.effective_review_depth,
        prompt_version: prompt_version,
        external_metadata: build_external_metadata(plan_docs: plan_docs, container_host: input[:container_host]),
        container_host: nil,
        status: "queued",
        temporal_workflow_id: input[:workflow_id] || AgentRun::CLAIMED_SENTINEL
      }
      attrs[:parent_workflow_id] = input[:parent_workflow_id] if input[:parent_workflow_id]

      created_new_run = false
      agent_run = ActiveRecord::Base.transaction do
        created_run = find_or_create_agent_run(attrs)
        created_new_run = created_run.previously_new_record?
        maybe_inject_style_guides!(
          agent_run: created_run,
          prompt_version: prompt_version,
          custom_prompt_provided: input[:custom_prompt].present?
        )
        attach_marketplace_entries(
          agent_run: created_run,
          manual_entry_ids: manual_marketplace_entry_ids,
          auto_attach_enabled: marketplace_auto_attach_enabled?(user_settings),
          account_auto_attach_required: marketplace_auto_attach_required?(project)
        )
        created_run
      end
      prompt_version = agent_run.prompt_version
      if created_new_run
        ExecutionAuditEvents::Lifecycle.record(
          event_name: "execution.requested",
          actor_id: "activities.create_agent_run",
          agent_run: agent_run
        )
        ExecutionAuditEvents::Lifecycle.record(
          event_name: "execution.queued",
          actor_id: "activities.create_agent_run",
          agent_run: agent_run
        )
      end
      log_runner_selection(agent_run: agent_run, **runner_selection_options, resolved_runner_id: provider_id, resolved_agent_type: agent_type)

      track_phase(
        agent_run_id: agent_run.id,
        agent_run: agent_run,
        phase_key: "create_agent_run",
        phase_group: "prompt",
        metadata: {
          prompt_version_id: prompt_version&.id,
          service_environment_prompt_blocks: service_environment_prompt_blocks,
          custom_prompt_provided: input[:custom_prompt].present?
        },
        started_at: agent_run.created_at
      ) do
        if goal == "create_feature" && issue.present?
          assessment = assess_feature_brief!(agent_run, project, issue)
          unless assessment.ready?
            initiate_feature_needs_input!(agent_run, project, issue, assessment.questions)
            next build_result(agent_run, user_settings, project, scope_result, paused: true)
          end
        end

        mark_issue_in_progress!(agent_run)

        # Select model for this run (creates a ModelSelection record for cost
        # tracking and audit). Non-fatal — runs proceed with default pricing
        # if no LlmModel records exist yet.
        select_model(agent_run)
        validate_tier_capability!(agent_run, user_settings)
        policy_evaluation = apply_policy_controls(agent_run)
        assign_configuration_bundle(agent_run)
        select_and_log_orchestration_strategy(agent_run)

        log_scope_analysis(agent_run, scope_result)

        logger.info(
          message: "agent_execution.agent_run_created",
          agent_run_id: agent_run.id,
          project_id: project_id,
          issue_id: issue_id,
          custom_prompt_provided: input[:custom_prompt].present?,
          prompt_version_id: prompt_version&.id
        )

        result = build_result(agent_run, user_settings, project, scope_result, paused: policy_evaluation.paused)
        result
      end
    end

    private

    def paused_resume_result(agent_run)
      {
        agent_run_id: agent_run.id,
        focus: agent_run.focus,
        runner_attempt_count: 1,
        agent_timeout_seconds: AGENT_TIMEOUT_DEFAULT,
        max_execution_seconds: effective_max_execution_seconds(agent_run.project, nil),
        paused: true
      }
    end

    def queued_resume_attempt
      Temporalio::Activity::Context.current_or_nil&.info&.attempt || 1
    end

    def claim_queued_resume_attempt!(agent_run, attempt)
      agent_run.with_lock do
        agent_run.reload
        raise_queued_resume_superseded!(agent_run, attempt) unless resumable_queued_run?(agent_run)

        previous_attempt = agent_run.external_metadata.dig("queued_run_resume", "attempt").to_i
        raise_queued_resume_superseded!(agent_run, attempt) if previous_attempt > attempt

        metadata = agent_run.external_metadata.deep_dup
        metadata["queued_run_resume"] = { "attempt" => attempt }
        agent_run.update!(external_metadata: metadata)
      end
    end

    def resume_queued_stage(agent_run, attempt, stage, allow_paused: false)
      ensure_queued_resume_attempt_current!(agent_run, attempt, allow_paused: allow_paused)
      started_at = monotonic_now
      record_queued_resume_stage(agent_run, attempt, stage, "started")
      result = yield
      ensure_queued_resume_attempt_current!(agent_run, attempt, allow_paused: allow_paused)
      record_queued_resume_stage(agent_run, attempt, stage, "completed", started_at: started_at)
      result
    rescue Temporalio::Error::CanceledError
      record_queued_resume_stage(agent_run, attempt, stage, "cancelled", started_at: started_at) if defined?(started_at)
      raise
    rescue => error
      record_queued_resume_stage(agent_run, attempt, stage, "failed", started_at: started_at, error: error) if defined?(started_at)
      raise
    end

    def ensure_queued_resume_attempt_current!(agent_run, attempt, allow_paused: false)
      agent_run.reload
      recorded_attempt = agent_run.external_metadata.dig("queued_run_resume", "attempt").to_i
      current_status = resumable_queued_run?(agent_run) || (allow_paused && agent_run.paused?)
      return if current_status && recorded_attempt == attempt

      raise_queued_resume_superseded!(agent_run, attempt)
    end

    def resumable_queued_run?(agent_run)
      agent_run.queued? || agent_run.running?
    end

    def raise_queued_resume_superseded!(_agent_run, _attempt)
      raise Temporalio::Error::ApplicationError.new(
        "Queued run resume attempt is no longer current",
        type: "QueuedRunResumeSuperseded",
        non_retryable: true
      )
    end

    def record_queued_resume_stage(agent_run, attempt, stage, outcome, started_at: nil, error: nil)
      metadata = {
        type: "queued_run_resume_stage",
        stage: stage,
        outcome: outcome,
        attempt: attempt,
        account_id: agent_run.project.account_id,
        project_id: agent_run.project_id
      }
      metadata[:elapsed_ms] = [ ((monotonic_now - started_at) * 1000).round, 0 ].max if started_at
      metadata[:error_class] = error.class.name if error
      agent_run.log!("system", "Queued run resume #{stage} #{outcome}", metadata: metadata)
    end

    # @spec TEMPORAL-ORCHESTRATION-009
    def reject_create_pr_awaiting_input!(issue, goal)
      return unless issue && goal == "create_pr" && clarification_pending?(issue)

      raise_issue_awaiting_input!(issue, goal)
    end

    # @spec TEMPORAL-ORCHESTRATION-009
    def mark_issue_in_progress!(agent_run)
      issue = agent_run.issue
      return unless issue
      return issue.update!(paid_state: "in_progress") unless clarification_pending?(issue)
      return issue.update!(paid_state: "in_progress") if answered_create_feature_resume?(agent_run, issue)
      return unless agent_run.create_pr_goal?

      raise_issue_awaiting_input!(issue, agent_run.goal)
    end

    # @spec TEMPORAL-ORCHESTRATION-009
    def clarification_pending?(issue)
      # @spec ISSUE-ANALYSIS-017 — the analyzer's positive verdict is
      # authoritative when it confirms the previously-asked question is
      # answered. The `AnalyzeIssueActivity#complete_run!` reconciliation
      # clears `needs_input_questions` and the local needs-input label on a
      # `sufficient_context: true` verdict, but a `create_pr` queue can
      # still race the next analyzer pass on the same issue: the stored
      # `needs_input_questions` payload may be a leftover from an earlier
      # round whose answer the analyzer has since confirmed. Treat the
      # leftover as resolved rather than re-running the rejection loop, so
      # the follow-up `create_pr` run can start (#4196). The
      # `paid_state: "needs_input"` and needs-input label checks remain
      # authoritative on their own — a fresh unanswered round still gates
      # the issue correctly even with a positive analyzer verdict, because
      # those two signals are only set by an active clarifying-question
      # round that has not been answered.
      return false if stale_clarification_resolved_by_analyzer?(issue)

      issue.paid_state == "needs_input" ||
        issue.has_label?(issue.project.enhance_issue_needs_input_label_name) ||
        issue.needs_input_questions.present?
    end

    # The issue still carries a leftover `needs_input_questions` payload,
    # but the analyzer has confirmed (`sufficient_context: true`) that the
    # answers resolve it. None of the active-clarification signals
    # (`paid_state: "needs_input"`, the needs-input label) are set, so the
    # stored payload is a stale artifact of an already-answered round —
    # let the follow-up `create_pr` run start.
    def stale_clarification_resolved_by_analyzer?(issue)
      return false unless issue.needs_input_questions.present?
      return false if issue.paid_state == "needs_input"
      return false if issue.has_label?(issue.project.enhance_issue_needs_input_label_name)
      return false unless issue.last_analyzer_sufficient_context == true
      return false unless issue.last_analyzed_at.present?

      true
    end

    def answered_create_feature_resume?(agent_run, issue)
      agent_run.create_feature_goal? &&
        !issue.has_label?(issue.project.enhance_issue_needs_input_label_name) &&
        issue.needs_input_questions.blank?
    end

    def raise_issue_awaiting_input!(issue, goal)
      raise Temporalio::Error::ApplicationError.new(
        "Cannot start #{goal} for issue ##{issue.github_number} while it awaits clarifying answers",
        type: "IssueAwaitingInput",
        non_retryable: true
      )
    end

    def ensure_trusted_issue_for_non_container_goal!(issue, goal)
      return unless issue.present? && NON_CONTAINER_GOALS.include?(goal)
      return if issue.trusted?

      logger.warn(
        message: "agent_execution.untrusted_issue_rejected",
        issue_id: issue.id,
        goal: goal,
        creator: issue.github_creator_login
      )
      raise Temporalio::Error::ApplicationError.new(
        "Cannot queue #{goal} for issue from untrusted user: #{issue.github_creator_login}",
        type: "UntrustedIssue",
        non_retryable: true
      )
    end

    # Idempotent on Temporal retry: when the workflow passes a real
    # `temporal_workflow_id`, reuse the AgentRun a previous attempt already
    # created instead of inserting a duplicate. The CLAIMED_SENTINEL fallback
    # (and a nil workflow id) cannot be used as a dedup key, so those paths
    # fall back to a plain create. Marketplace attachment and the post-create
    # setup steps are all idempotent when re-run against the same run.
    def find_or_create_agent_run(attrs)
      workflow_id = attrs[:temporal_workflow_id]
      if workflow_id.blank? || workflow_id == AgentRun::CLAIMED_SENTINEL
        validate_planned_host!(attrs)
        return AgentRun.create!(**attrs)
      end

      AgentRun.find_or_create_by!(temporal_workflow_id: workflow_id) do |run|
        validate_planned_host!(attrs)
        run.assign_attributes(attrs)
      end
    end

    # @spec CONTAINER-RUNTIME-073
    # Deterministic for the current host/runner state, so the rejection is
    # non-retryable: a Temporal retry would re-run the full create pipeline
    # for the same outcome before the child finally fails.
    def validate_planned_host!(attrs)
      container_host = attrs[:external_metadata]["planned_container_host"]
      return if container_host.blank? || NON_CONTAINER_GOALS.include?(attrs[:goal])

      project = attrs.fetch(:project)
      runner = AgentRuns::RunnerResolver.selected_runner(project: project, runner_id: attrs[:runner_id])
      unless runner
        raise_invalid_docker_host_selection!("A resolved runner is required to validate the planned Docker host.")
      end

      begin
        Containers::ResolveHostForRun.call(project: project, account: project.account, runner: runner,
          requested_container_host: container_host)
      rescue Containers::ResolveHostForRun::InvalidDockerHostSelectionError => e
        raise_invalid_docker_host_selection!(e.message)
      end
    end

    def raise_invalid_docker_host_selection!(message)
      raise Temporalio::Error::ApplicationError.new(
        message,
        type: "InvalidDockerHostSelection",
        non_retryable: true
      )
    end

    def resolve_runner_selection(project:, requested_agent_type:, requested_runner_id:, goal:, respect_requested: true,
                                effective_runner: nil)
      AgentRuns::RunnerResolver.call(
        project: project,
        goal: goal,
        requested_agent_type: requested_agent_type,
        requested_runner_id: requested_runner_id,
        respect_requested: respect_requested,
        effective_runner: effective_runner,
        logger: logger
      )
    end

    def build_external_metadata(plan_docs:, container_host:)
      metadata = plan_docs.empty? ? {} : { "plan_docs" => plan_docs }
      metadata["planned_container_host"] = container_host if container_host.present?
      metadata
    end

    def normalize_plan_docs(raw_docs)
      Array(raw_docs).filter_map do |doc|
        next unless doc.respond_to?(:[])

        name = doc[:name] || doc["name"]
        { "name" => name.to_s } if name.present?
      end
    end

    def build_lid_planning_prompt(project:, custom_prompt:, plan_docs:, goal:)
      return custom_prompt unless goal == "lid_planning"
      return custom_prompt if custom_prompt.present?

      Prompts::BuildForLidPlanning.call(
        project_name: project.full_name,
        project_description: Prompts::BuildForLidPlanning.project_description_for(project),
        plan_docs: plan_docs,
        adoption: project.lid_mode.blank?
      )
    end

    # Resumed queued runs carry plan_doc_source and/or metadata plan_docs
    # from the controller/MCP, which leaves custom_prompt blank for
    # lid_planning goals. Build and persist the prompt eagerly so
    # apply_policy_controls and the audit trail see the same prompt the
    # create path produces.
    # @spec LID-RUNS-005
    def ensure_lid_planning_prompt!(agent_run)
      return unless agent_run.lid_planning_goal? && agent_run.custom_prompt.blank?

      plan_docs = []
      plan_docs << { name: agent_run.plan_doc_source } if agent_run.plan_doc_source.present?
      plan_docs.concat(agent_run.external_metadata.fetch("plan_docs", []))
      prompt = build_lid_planning_prompt(
        project: agent_run.project,
        custom_prompt: nil,
        plan_docs: plan_docs,
        goal: agent_run.goal
      )
      agent_run.update!(custom_prompt: prompt) if prompt.present?
    end

    def maybe_inject_style_guides!(agent_run:, prompt_version:, custom_prompt_provided:)
      prompt = agent_run.custom_prompt
      return if prompt.blank?
      return if custom_prompt_provided || prompt_version.nil?

      prompt = StyleGuides::InjectIntoPrompt.call(
        prompt: prompt,
        project: agent_run.project,
        agent_run: agent_run,
        source: self.class.name
      )
      prompt = ProjectConventions::InjectIntoPrompt.call(prompt: prompt, project: agent_run.project)
      return if prompt == agent_run.custom_prompt

      agent_run.update!(custom_prompt: prompt)
    end

    def resolve_and_validate_runner_selection!(project:, issue:, requested_agent_type:, requested_runner_id:, goal:, respect_requested:)
      provider_id = nil
      agent_type = nil
      provider_id, agent_type = resolve_runner_selection(
        project: project,
        requested_agent_type: requested_agent_type,
        requested_runner_id: requested_runner_id,
        goal: goal,
        respect_requested: respect_requested
      )

      validate_requested_runner_resolution!(
        project: project,
        requested_runner_id: requested_runner_id,
        resolved_runner_id: provider_id
      )

      validate_runnable_runner!(project: project, runner_id: provider_id, agent_type: agent_type, goal: goal)
      [ provider_id, agent_type ]
    rescue Temporalio::Error::ApplicationError => error
      log_runner_selection(
        project: project,
        issue: issue,
        goal: goal,
        requested_agent_type: requested_agent_type,
        requested_runner_id: requested_runner_id,
        respect_requested: respect_requested,
        resolved_runner_id: provider_id,
        resolved_agent_type: agent_type,
        outcome: "failed",
        error: error
      )
      raise
    end

    def refresh_automatic_run_runner!(agent_run)
      return [ agent_run.runner_id, agent_run.agent_type ] if !agent_run.automatic? || agent_run.selected_runner_only? ||
        (agent_run.runner_id.present? && agent_run.execution_assignment_owned?)

      resolve_runner_selection(
        project: agent_run.project,
        requested_agent_type: nil,
        requested_runner_id: nil,
        goal: agent_run.goal,
        respect_requested: false,
        effective_runner: agent_run.effective_runner
      )
    end

    # @spec TEMPORAL-ORCHESTRATION-019
    def resume_queued_run(agent_run_id)
      agent_run = AgentRun.find(agent_run_id)
      attempt = queued_resume_attempt

      unless resumable_queued_run?(agent_run)
        logger.warn(
          message: "agent_execution.resume_queued_run_unexpected_status",
          agent_run_id: agent_run.id,
          current_status: agent_run.status,
          project_id: agent_run.project_id
        )
        return paused_resume_result(agent_run) if agent_run.paused?

        raise_queued_resume_superseded!(agent_run, attempt)
      end

      claim_queued_resume_attempt!(agent_run, attempt)
      resume_queued_stage(agent_run, attempt, "runner_revalidation") { validate_and_sync_resumed_runner!(agent_run) }

      if agent_run.create_feature_goal? && agent_run.issue.present?
        assessment = resume_queued_stage(agent_run, attempt, "feature_assessment") do
          assess_feature_brief!(agent_run, agent_run.project, agent_run.issue)
        end
        unless assessment.ready?
          resume_queued_stage(agent_run, attempt, "feature_needs_input", allow_paused: true) do
            initiate_feature_needs_input!(agent_run, agent_run.project, agent_run.issue, assessment.questions)
          end
          return {
            agent_run_id: agent_run.id,
            focus: agent_run.focus,
            runner_attempt_count: 1,
            agent_timeout_seconds: AGENT_TIMEOUT_DEFAULT,
            max_execution_seconds: effective_max_execution_seconds(agent_run.project, nil),
            paused: true
          }
        end
      end

      resume_queued_stage(agent_run, attempt, "issue_state_publication") { mark_issue_in_progress!(agent_run) }
      resume_queued_stage(agent_run, attempt, "model_selection") { select_model(agent_run) } unless agent_run.model_selection
      resume_queued_stage(agent_run, attempt, "prompt_preparation") { ensure_lid_planning_prompt!(agent_run) }
      user_settings = resume_queued_stage(agent_run, attempt, "user_settings") { resolve_user_settings(agent_run.project) }
      resume_queued_stage(agent_run, attempt, "tier_validation") { validate_tier_capability!(agent_run, user_settings) }
      resume_queued_stage(agent_run, attempt, "marketplace_attachment") do
        attach_marketplace_entries_for_resume(
          agent_run: agent_run,
          user_settings: user_settings,
          force: false,
          account_auto_attach_required: marketplace_auto_attach_required?(agent_run.project)
        )
      end
      policy_evaluation = resume_queued_stage(agent_run, attempt, "policy_evaluation", allow_paused: true) do
        apply_policy_controls(agent_run)
      end
      return paused_resume_result(agent_run) if policy_evaluation.paused

      resume_queued_stage(agent_run, attempt, "configuration_bundle_assignment") { assign_configuration_bundle(agent_run) }
      resume_queued_stage(agent_run, attempt, "strategy_selection") { select_and_log_orchestration_strategy(agent_run) }

      # A terminal update can race the final stage's completion check. Recheck
      # immediately before returning the payload that admits RunAgent.
      ensure_queued_resume_attempt_current!(agent_run, attempt)

      logger.info(
        message: "agent_execution.queued_run_resumed",
        agent_run_id: agent_run.id,
        account_id: agent_run.project.account_id,
        project_id: agent_run.project_id,
        issue_id: agent_run.issue_id,
        schedule_to_start_seconds: schedule_to_start_seconds(agent_run)
      )
      record_schedule_to_start_metric(agent_run)

      build_result(agent_run, user_settings, agent_run.project, nil, paused: policy_evaluation.paused)
        .merge(audit_timeout_seconds: audit_timeout_seconds(agent_run))
    end

    def audit_timeout_seconds(agent_run)
      return unless agent_run.layered_verification_audit_goal?

      agent_run.external_metadata.dig("layered_verification", "budget", "max_minutes").to_i.minutes.to_i
    end

    def record_schedule_to_start_metric(agent_run)
      agent_run.log!(
        "metric",
        {
          metric_name: "schedule_to_start_latency",
          seconds: schedule_to_start_seconds(agent_run),
          account_id: agent_run.project.account_id,
          project_id: agent_run.project_id,
          queue: Paid.agent_task_queue
        }.to_json,
        metadata: { type: "schedule_to_start_latency", account_id: agent_run.project.account_id }
      )
    end

    def schedule_to_start_seconds(agent_run)
      [ (Time.current - agent_run.queue_entered_at_for_current_episode).to_f, 0.0 ].max.round(3)
    end

    def analyze_scope(issue)
      return unless issue&.body.present?

      ScopeAnalysis::Analyze.call(text: issue.body)
    end

    def attach_marketplace_entries_for_resume(agent_run:, user_settings:, force: false, account_auto_attach_required: false)
      attachments = agent_run.agent_run_marketplace_entries
      return rerender_marketplace_entries_for_resume(
        agent_run: agent_run,
        account_auto_attach_required: account_auto_attach_required
      ) if attachments.exists? && force
      return if attachments.exists?
      return unless should_attach_marketplace_entries_on_resume?(agent_run, account_auto_attach_required)

      attach_marketplace_entries(
        agent_run: agent_run,
        auto_attach_enabled: marketplace_auto_attach_enabled?(user_settings),
        account_auto_attach_required: account_auto_attach_required
      )
    end

    def attach_marketplace_entries(agent_run:, auto_attach_enabled:, manual_entry_ids: nil, account_auto_attach_required: false)
      MarketplaceEntries::AttachToRun.call(
        agent_run: agent_run,
        manual_entry_ids: manual_entry_ids,
        auto_attach_enabled: auto_attach_enabled,
        account_auto_attach_required: account_auto_attach_required
      )
    rescue => e
      log_marketplace_attachment_failure(agent_run: agent_run, error: e)
      raise if account_auto_attach_required || Array(manual_entry_ids).any?
      raise unless ignorable_marketplace_attachment_error?(e)
    end

    def rerender_marketplace_entries_for_resume(agent_run:, account_auto_attach_required: false)
      MarketplaceEntries::RerenderForRun.call(agent_run: agent_run)
    rescue => e
      log_marketplace_attachment_failure(agent_run: agent_run, error: e)
      raise if account_auto_attach_required
      raise unless ignorable_marketplace_attachment_error?(e)
    end

    def should_attach_marketplace_entries_on_resume?(agent_run, account_auto_attach_required)
      return true if account_auto_attach_required
      return false if agent_run.manual?

      true
    end

    def log_marketplace_attachment_failure(agent_run:, error:)
      logger.warn(
        message: "agent_execution.marketplace_attachment_failed",
        agent_run_id: agent_run.id,
        error_class: error.class.name,
        error: error.message
      )
    end

    def ignorable_marketplace_attachment_error?(error)
      error.is_a?(ActiveRecord::RecordNotFound) || error.is_a?(ActiveRecord::RecordInvalid)
    end

    def marketplace_auto_attach_enabled?(user_settings)
      user_settings&.marketplace_auto_attach_enabled?
    end

    def marketplace_auto_attach_required?(project)
      project.account.tenant_setting&.marketplace_auto_attach_required?
    end

    def log_scope_analysis(agent_run, scope_result)
      return unless scope_result

      logger.info(
        message: "agent_execution.scope_analysis_complete",
        agent_run_id: agent_run.id,
        should_decompose: scope_result.should_decompose?,
        confidence: scope_result.confidence,
        sub_components: scope_result.sub_components
      )
    end

    def select_model(agent_run)
      Models::Select.call(agent_run: agent_run)
    rescue => e
      logger.warn(
        message: "agent_execution.model_selection_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message,
        backtrace: e.backtrace&.first(5)
      )
    end

    # @spec RUNNER-FALLBACK-010
    # Fails fast at enqueue/resume time when the run's requested tier cannot
    # be satisfied by any runner in the dispatch order (#4093): the
    # misconfiguration surfaces here, before container provisioning burns a
    # dispatch cycle, instead of as a NoTierCapableRunner failure inside
    # RunAgentActivity. The dispatch-time tier filter remains the final gate
    # for config drift that flips feasibility after this check passes.
    # analyze_issue runs never dispatch through RunAgentActivity's tier
    # filter, so they are out of scope.
    def validate_tier_capability!(agent_run, user_settings)
      return if agent_run.paused? || agent_run.finished?
      return if agent_run.goal == "analyze_issue"
      # An explicit per-run model request routes by the exact pinned model, not
      # a catalog tier. Each dispatch candidate revalidates that exact model
      # (RUNNER-FALLBACK-024), so this generic tier gate must not fail the pin
      # at enqueue time for a runner that lacks the model's tier configuration.
      return if agent_run.explicit_model_request?

      tier = agent_run.model_selection&.tier.presence || agent_run.model_selection&.llm_model&.tier
      return if tier.blank?

      candidates = Runners::TierCapability.dispatch_candidates(agent_run: agent_run, user_settings: user_settings)
      return if candidates.empty?
      return if Runners::TierCapability.any_supports_tier?(candidates, tier, user: user_settings&.user)

      error_message = "No runner supports tier #{tier}. Configure a #{tier}-tier model on a runner " \
                      "in the dispatch order (or clear the model preference pinning #{tier}) before queueing runs."
      agent_run.fail!(error: error_message) unless agent_run.finished?

      raise Temporalio::Error::ApplicationError.new(
        error_message,
        type: "NoTierCapableRunner",
        non_retryable: true
      )
    end

    def assign_configuration_bundle(agent_run)
      ConfigurationBundles::AssignToRun.call(agent_run: agent_run)
    end

    def select_and_log_orchestration_strategy(agent_run)
      result = Strategies::Select.call(
        decision_type: "issue_execution",
        project: agent_run.project,
        task_type: agent_run.goal,
        context: {
          "goal" => agent_run.goal,
          "agent_type" => agent_run.agent_type,
          "focus" => agent_run.focus
        }
      )

      OrchestrationDecision.create!(
        project: agent_run.project,
        agent_run: agent_run,
        decision_type: "issue_execution",
        actor: self.class.name,
        strategy_version: result.strategy_version,
        context: {
          "decision_status" => result.found? ? "applied" : "noop",
          "scope" => result.scope.to_s,
          "strategy" => result.to_s,
          "matched_rule_count" => result.matched_rule_count
        },
        inputs: {
          "goal" => agent_run.goal,
          "agent_type" => agent_run.agent_type,
          "focus" => agent_run.focus
        },
        outputs: result.content,
        outcome_references: []
      )
    rescue => e
      logger.warn(
        message: "agent_execution.orchestration_strategy_selection_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message
      )
    end

    def apply_policy_controls(agent_run)
      evaluation = PolicyControls::Evaluate.call(
        project: agent_run.project,
        issue: agent_run.issue,
        goal: agent_run.goal,
        runner: agent_run.runner,
        model: agent_run.model_selection&.llm_model,
        prompt: agent_run.custom_prompt,
        target_branch: agent_run.project.default_branch,
        service_containers: agent_run.project.service_containers
      )

      attributes = {
        guardrail_context: agent_run.guardrail_context.to_h.merge(
          "policy_controls" => evaluation.to_h
        )
      }
      if agent_run.custom_prompt.present? || evaluation.sanitized_prompt.present?
        attributes[:custom_prompt] = evaluation.sanitized_prompt if evaluation.sanitized_prompt != agent_run.custom_prompt
      end

      if evaluation.paused
        attributes[:status] = "paused"
        attributes[:paused_at] = Time.current
        attributes[:error_message] = evaluation.reason
      end

      agent_run.update!(attributes)

      return evaluation unless evaluation.paused

      logger.info(
        message: "agent_execution.policy_controls_paused",
        agent_run_id: agent_run.id,
        project_id: agent_run.project_id,
        reason: evaluation.reason,
        risk_score: evaluation.risk_score
      )
      evaluation
    end

    def resolve_user_settings(project)
      AgentRuns::UserSettingsResolver.call(project: project, strict: false)
    end

    def log_runner_selection(project:, goal:, resolved_agent_type:, resolved_runner_id:, issue: nil, agent_run: nil,
      requested_agent_type: nil, requested_runner_id: nil, respect_requested: false, outcome: "selected", error: nil)
      AgentRuns::RunnerSelectionLogger.call(
        project: project,
        issue: issue,
        agent_run: agent_run,
        goal: goal,
        requested_agent_type: requested_agent_type,
        requested_runner_id: requested_runner_id,
        respect_requested: respect_requested,
        resolved_runner_id: resolved_runner_id,
        resolved_agent_type: resolved_agent_type,
        outcome: outcome,
        error: error
      )
    end

    def runner_attempt_count_for(agent_run, user_settings)
      Activities::RunAgentActivity.runner_attempt_count_for_run(
        agent_run: agent_run,
        user_settings: user_settings
      )
    end

    def effective_max_execution_seconds(project, user_settings)
      user_settings&.max_execution_seconds || project.max_execution_seconds
    end

    # @spec POLYGLOT-TEST-003
    def test_command_for(project)
      Prompts::LanguageCommands.format_for_prompt(Prompts::LanguageCommands.test_commands_for(project))
    end

    # @spec POLYGLOT-TEST-003
    def lint_command_for(project)
      Prompts::LanguageCommands.format_for_prompt(Prompts::LanguageCommands.lint_commands_for(project))
    end

    def validate_runnable_runner!(project:, runner_id:, agent_type:, goal:)
      return if goal.in?(NON_CONTAINER_GOALS)

      runner = resolved_runner!(project: project, runner_id: runner_id)
      if runner
        raise_no_runnable_provider!(
          "No runnable runner available for project (runner_id=#{runner.id}, enabled_for_agent_runs=#{runner.enabled_for_agent_runs?})"
        ) unless runner.enabled_for_agent_runs?

        warn_if_rate_limited(runner, project: project, goal: goal)
        return
      end

      provider_key = RunnerSupport.runner_key_for_agent_type(agent_type)
      return if RunnerSupport.container_executable_runner_key?(provider_key)

      raise_no_runnable_provider!("No runnable runner available for project (agent_type=#{agent_type})")
    end

    def resolved_runner!(project:, runner_id:)
      runner = AgentRuns::RunnerResolver.selected_runner(project: project, runner_id: runner_id)
      raise_unresolved_runner!(project: project, runner_id: runner_id) if runner_id.present? && runner.nil?

      runner
    end

    def validate_requested_runner_resolution!(project:, requested_runner_id:, resolved_runner_id:)
      return if requested_runner_id.blank?
      return if requested_runner_id.to_s == resolved_runner_id.to_s
      return if AgentRuns::RunnerResolver.selected_runner(project: project, runner_id: requested_runner_id)

      raise_unresolved_runner!(project: project, runner_id: requested_runner_id)
    end

    def raise_unresolved_runner!(project:, runner_id:)
      return if runner_id.blank?

      raise_no_runnable_provider!("No runnable runner available for project (project_id=#{project.id}, runner_id=#{runner_id}, resolved=false)")
    end

    def warn_if_rate_limited(runner, project:, goal:)
      runner_state = runner.user.runner_states.find_by(runner_name: runner.state_key)
      return unless runner_state&.rate_limited?

      logger.warn(
        message: "agent_execution.selected_runner_rate_limited",
        project_id: project.id,
        runner_id: runner.id,
        runner_key: runner.runner_key,
        runner_state_name: runner.state_key,
          agent_type: Runner.agent_type_for(runner.runner_key),
        goal: goal,
        rate_limited_until: runner_state.rate_limited_until
      )
    end

    def validate_and_sync_resumed_runner!(agent_run)
      provider_id, agent_type = refresh_automatic_run_runner!(agent_run)
      validate_runnable_runner!(
        project: agent_run.project,
        runner_id: provider_id,
        agent_type: agent_type,
        goal: agent_run.goal
      )
      sync_runner_selection!(agent_run, runner_id: provider_id, agent_type: agent_type)
    end

    def sync_runner_selection!(agent_run, runner_id:, agent_type:)
      return false if agent_run.runner_id == runner_id && agent_run.agent_type == agent_type

      agent_run.update!(
        runner: Runner.kept_only.find_by(id: runner_id),
        agent_type: agent_type
      )
      true
    end

    def raise_no_runnable_provider!(message)
      raise Temporalio::Error::ApplicationError.new(
        message,
        type: "NoRunnableProvider",
        non_retryable: true
      )
    end
    # Returns a result hash for CreateAgentRunActivity, factoring in pause state.
    def build_result(agent_run, user_settings, project, scope_result, paused: false)
      {
        agent_run_id: agent_run.id,
        focus: agent_run.focus,
        runner_attempt_count: runner_attempt_count_for(agent_run, user_settings),
        agent_timeout_seconds: user_settings&.agent_timeout_seconds || AGENT_TIMEOUT_DEFAULT,
        issue_goal_timeout_seconds: user_settings&.issue_goal_timeout_seconds || Activities::RunAgentActivity::DEFAULT_ISSUE_GOAL_TIMEOUT,
        max_execution_seconds: effective_max_execution_seconds(project, user_settings),
        scope_analysis: scope_result ? {
          should_decompose: scope_result.should_decompose?,
          confidence: scope_result.confidence,
          sub_components: scope_result.sub_components
        } : nil,
        paused: paused,
        tdd_phase: agent_run.tdd_phase,
        runner_id: agent_run.runner_id
      }
    end

    # @spec FEATURE-CREATION-001 @spec FEATURE-CREATION-002
    def assess_feature_brief!(agent_run, project, issue)
      metadata = agent_run.external_metadata.is_a?(Hash) ? agent_run.external_metadata : {}
      assessment = Features::ClarifyingQuestions::Analyze.call(
        project: project,
        issue: issue,
        feature_brief: metadata.fetch("feature_brief", {}),
        agent_run: agent_run
      )
      agent_run.update!(external_metadata: metadata.merge("feature_brief" => assessment.feature_brief))
      assessment
    rescue Features::ClarifyingQuestions::Analyze::InvalidResponse => e
      raise Temporalio::Error::ApplicationError.new(
        e.message,
        type: "FeatureClarificationAnalysisFailed",
        non_retryable: true
      )
    end

    # Posts adaptive clarifying questions on the feature's GitHub issue,
    # applies the needs-input label, and pauses the run so the user can answer
    # before the agent begins work.
    # @spec TEMPORAL-ORCHESTRATION-007
    def initiate_feature_needs_input!(agent_run, project, issue, questions)
      client = project.client

      persist_feature_needs_input!(agent_run, project, issue, client, questions) if client

      agent_run.update!(status: "paused", paused_at: Time.current)

      logger.info(
        message: "agent_execution.create_feature_needs_input",
        agent_run_id: agent_run.id,
        issue_id: issue.id,
        issue_number: issue.github_number
      )
    end

    def persist_feature_needs_input!(agent_run, project, issue, client, questions)
      return if clarification_already_pending?(issue)

      round_id = feature_clarification_round_id(agent_run)
      question_comment = build_feature_clarifying_questions_comment(questions, round_id: round_id)
      if upstream_issue_write_skipped?(project, "create_feature_clarification", issue: issue, agent_run_id: agent_run.id)
        issue.update!(paid_state: "needs_input", needs_input_questions: questions)
        agent_run.log!("stdout", question_comment)
        return
      end

      post_clarification_comment_unless_present!(client, project, issue, question_comment, round_id)
      persist_needs_input_state!(project, issue, client, question_comment)
    end

    def clarification_already_pending?(issue)
      issue.paid_state == "needs_input" && issue.needs_input_questions.present?
    end

    def feature_clarification_round_id(agent_run)
      return agent_run.external_metadata[AgentRun::FEATURE_CLARIFICATION_ROUND_ID_METADATA_KEY] if
        agent_run.external_metadata[AgentRun::FEATURE_CLARIFICATION_ROUND_ID_METADATA_KEY].present?

      round_id = SecureRandom.uuid
      agent_run.update!(external_metadata: agent_run.external_metadata.merge(
        AgentRun::FEATURE_CLARIFICATION_ROUND_ID_METADATA_KEY => round_id
      ))
      round_id
    end

    def post_clarification_comment_unless_present!(client, project, issue, question_comment, round_id)
      return if clarification_comment_posted?(client, project, issue, round_id)

      client.add_comment(project.full_name, issue.github_number, question_comment)
    end

    def clarification_comment_posted?(client, project, issue, round_id)
      marker = "<!-- paid:create-feature-clarification:#{round_id} -->"
      Array(client.issue_comments(project.full_name, issue.github_number)).any? do |comment|
        comment_body(comment).include?(marker)
      end
    end

    def comment_body(comment)
      return comment.body.to_s if comment.respond_to?(:body)
      return comment.to_s unless comment.respond_to?(:fetch)

      comment.fetch("body", "").to_s
    end

    def persist_needs_input_state!(project, issue, client, question_comment)
      label = project.enhance_issue_needs_input_label_name
      Projects::EnsureStandardLabels.call_best_effort(project: project, logger: logger)
      client.add_labels_to_issue(project.full_name, issue.github_number, [ label ])
      issue.update!(
        paid_state: "needs_input",
        labels: Array(issue.labels) | [ label ],
        needs_input_questions: ClarifyingQuestions::Parse.call(comment_body: question_comment)
      )
    end

    # Builds the existing enhancement-marker comment shape around questions
    # generated by the semantic feature-brief assessment.
    def build_feature_clarifying_questions_comment(questions, round_id: nil)
      marker = "<!-- paid:enhance-issue -->"
      round_marker = "<!-- paid:create-feature-clarification:#{round_id} -->" if round_id
      question_lines = questions.each_with_index.map { |q, i| "#{i + 1}. #{q}" }.join("\n")

      <<~COMMENT
        #{marker}
        #{round_marker}

        ## Clarifying questions

        I reviewed the supplied feature brief and available project context. I need the following decisions before I can write a reliable specification.

        #{question_lines}

        ## Next steps

        Please reply to this issue with your answers. Once all questions are addressed, the agent will resume and create the feature specification.
      COMMENT
    end
  end
end
