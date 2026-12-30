# frozen_string_literal: true

module Projects
  class AgentRunsController < ApplicationController
    include AgentRunCancellable
    include AgentRunFilterOptions
    include AuditLogging

    NoRunnableRunnerError = Class.new(StandardError)
    InvalidDockerHostSelectionError = Containers::ResolveHostForRun::InvalidDockerHostSelectionError
    InvalidManualModelError = Class.new(StandardError)
    InvalidManualGoalError = Class.new(StandardError)

    before_action :set_project
    before_action :set_agent_run, only: [
      :show, :cancel, :retry, :retry_source_closure, :refresh_auth, :diagnose_error, :resume, :terminate, :provenance,
      :promote_session_summary, :reassess_conflict_repair_scope, :grant_time_limit_recovery
    ]

    def index
      # @spec AGENT-RUNS-INDEX-001 AGENT-RUNS-INDEX-004
      authorize @project, :show?
      base_scope = @project.agent_runs.excluding_synthetic.includes(:runner, project: [ :created_by, :account ], issue: :project)
      @q = base_scope.ransack(params[:q])
      @q.sorts = "created_at desc" if @q.sorts.empty?
      @pagy, @agent_runs = pagy(@q.result)
      AgentRun.preload_final_runner_records(@agent_runs)
      AgentRun.preload_source_pull_requests(@agent_runs)
      AgentRun.preload_created_issue_records(@agent_runs)
      cache_key = AgentRun.runner_options_cache_key_for(account_id: @project.account_id, project_id: @project.id)
      @runner_options = base_scope.distinct_effective_runner_options(account_id: @project.account_id, cache_key: cache_key)
      filter_options_cache_key = AgentRun.filter_options_cache_key_for(account_id: @project.account_id, project_id: @project.id)
      @filter_options = available_filter_options(base_scope, cache_key: filter_options_cache_key)
    end

    # @spec EXECUTION-ISOLATION-005 @spec AUTOMATION-PHASES-008 @spec AUTOMATION-PHASES-010
    def show
      authorize @agent_run
      @retry_runner_options = retry_runner_options_for(@agent_run)
      @retry_docker_host_options = available_docker_host_options(
        include_inherit: true,
        runner: @agent_run.runner || current_retry_runner_for(@agent_run)
      )
      @quality_metrics = @agent_run.quality_metrics.with_composite_score.load
      @logs = @agent_run.agent_run_logs.order(created_at: :asc).limit(500).load
      @phase_timeline = @agent_run.agent_run_phases.load
      @phase_summary = @agent_run.phase_summary(phases: @phase_timeline.to_a)
      @final_runner_record = @agent_run.final_runner_record
      @attempted_runners_by_routing_key = @agent_run.attempted_runners_by_routing_key
      @egress_policy_snapshot = @agent_run.egress_policy_snapshot
      egress_audit_events = @agent_run.egress_security_events.audit_visible
      @egress_security_events = egress_audit_events.recent.limit(50).load
      @egress_denied_event_count = egress_audit_events.count
      @session_summary = @agent_run.agent_run_session_summary
      @first_implementation_priority_available = policy(@project).run_agent? &&
        AgentRuns::PrioritizeFirstImplementation.eligible?(agent_run: @agent_run)
      load_continuation_authority
    end

    def provenance
      authorize @agent_run, :show?

      @provenance = RunProvenanceBuilder.new(@agent_run).build

      respond_to do |format|
        format.html
        format.json { render json: @provenance }
      end
    end

    # Returns docker host select options filtered by the supplied runner
    # identifier. The new and retry forms call this on runner change so the
    # visible host list stays in sync with runner compatibility, since the
    # server is the authoritative source for credential-aware eligibility.
    def docker_host_options
      authorize @project, :run_agent?
      runner = runner_for_docker_host_param
      placement_context = docker_host_selection_context(runner: runner)

      render json: {
        runner_identifier: params[:runner].to_s.presence,
        selected_host_identifier: current_eligible_host_identifier(eligible_hosts: placement_context[:eligible_hosts]),
        options: available_docker_host_options(
          include_inherit: true,
          eligible_hosts: placement_context[:eligible_hosts]
        )
      }
    end

    def cancel
      authorize @agent_run
      cancel_agent_run(@agent_run, redirect_path: project_agent_run_path(@project, @agent_run))
    end

    # @spec SESSION-SUMMARY-004
    def promote_session_summary
      authorize @project, :update?
      summary = @agent_run.agent_run_session_summary

      if summary.nil?
        redirect_to project_agent_run_path(@project, @agent_run), alert: "No session summary is available to promote."
        return
      end

      change_intent = Knowledge::SessionSummaries::Promote.call(session_summary: summary, user: current_user)
      redirect_to project_change_intent_path(@project, change_intent),
        notice: "Session summary promoted to a draft Change Intent Record. Review and approve it to add it to the knowledge base."
    rescue ActiveRecord::RecordInvalid => e
      redirect_to project_agent_run_path(@project, @agent_run), alert: e.message
    rescue ArgumentError => e
      redirect_to project_agent_run_path(@project, @agent_run), alert: e.message
    end

    def new
      authorize @project, :run_agent?
      selected_goal = params[:goal].presence || "create_pr"
      # @spec UNIFIED-WORK-ITEMS-005 — the form can be prefilled from an
      # assigned unified ticket while the rollout guard is enabled.
      @work_item = resolve_work_item
      @default_runner_identifiers_by_goal = AgentRun::GOALS.index_with do |goal|
        settings_owner&.settings&.default_runner_identifier_for_goal(goal)
      end.compact
      @default_runner_identifier = @default_runner_identifiers_by_goal[selected_goal]
      @available_run_runner_options = available_run_runner_options
      @available_docker_host_options = available_docker_host_options(
        include_inherit: true,
        runner: default_runner_for_goal(selected_goal)
      )
      @marketplace_entries = marketplace_entries_for_new_run.to_a
      @issues = @project.issues
        .issues_only
        .where(github_state: "open")
        .order(github_number: :desc)
        .to_a
      issue_ids = @issues.map(&:id)
      @issues_with_active_runs = @project.agent_runs
        .where(issue_id: issue_ids, goal: "enhance_issue", status: AgentRun::UNFINISHED_STATUSES)
        .distinct
        .pluck(:issue_id)
        .to_set
      @paid_prs_by_issue_id = Issue.open_paid_generated_prs_by_issue_id(
        project: @project, issue_ids: issue_ids
      )
      @issue_enhancement_rounds = @project.agent_runs
        .where(issue_id: issue_ids, goal: "enhance_issue")
        .where.not(status: AgentRun::UNFINISHED_STATUSES)
        .group(:issue_id)
        .count
      @pull_requests = @project.issues
        .pull_requests_only
        .where(github_state: "open")
        .order(github_number: :desc)

      @pull_requests = @pull_requests.to_a
      pr_numbers = @pull_requests.map(&:github_number)
      @prs_with_active_runs = @project.agent_runs
        .where(source_pull_request_number: pr_numbers, status: AgentRun::UNFINISHED_STATUSES)
        .distinct
        .pluck(:source_pull_request_number)
        .to_set

      @pr_priority_tiers = compute_pr_priority_tiers(@pull_requests)
      load_manual_start_plan(selected_goal)
      @continuation_plans_by_goal = continuation_plans_by_goal
    end

    def create
      authorize @project, :run_agent?

      goal = manual_create_goal
      @requested_model = manual_model_request
      custom_prompt = params[:custom_prompt]&.strip.presence
      issue = resolve_issue
      work_item = resolve_work_item
      priority_tier = resolve_priority_tier
      blocked_by_issue_ids = resolve_blocked_by_issue_ids
      plan_docs = resolve_plan_docs

      if (plan = manual_start_plan(goal: goal))
        plan.call
        if manual_start_policy_changed?(plan)
          flash[:alert] = updated_policy_alert(plan)
          redirect_to new_project_agent_run_path(@project, goal: goal)
          return
        end
        @manual_start_plan = plan
      end

      if goal == "review"
        pr_ids = Array(params[:pull_request_ids]).filter_map { |id| Integer(id, exception: false) }.select(&:positive?)
        if pr_ids.empty?
          redirect_to new_project_agent_run_path(@project, goal: goal),
            alert: "Please select at least one pull request to review."
          return
        end

        create_review_runs_and_redirect(
          pr_ids: pr_ids,
          on_error_path: new_project_agent_run_path(@project, goal: goal),
          custom_prompt: custom_prompt,
          goal: goal
        )
      elsif goal == "enhance_issue"
        if work_item
          create_run_and_redirect(
            on_error_path: new_project_agent_run_path(@project, goal: goal),
            work_item: work_item,
            custom_prompt: custom_prompt,
            goal: goal,
            priority_tier: priority_tier,
            blocked_by_issue_ids: blocked_by_issue_ids,
            plan_docs: plan_docs
          )
          return
        end

        issue_ids = Array(params[:issue_ids]).filter_map { |id| Integer(id, exception: false) }.select(&:positive?)
        if issue_ids.empty?
          redirect_to new_project_agent_run_path(@project, goal: goal),
            alert: "Please select at least one issue to enhance."
          return
        end

        create_enhance_issue_runs_and_redirect(
          issue_ids: issue_ids,
          on_error_path: new_project_agent_run_path(@project, goal: goal),
          custom_prompt: custom_prompt,
          goal: goal,
          priority_tier: priority_tier
        )
      elsif goal == "create_feature"
        feature_description = params[:feature_description]&.strip.presence
        unless feature_description
          redirect_to new_project_agent_run_path(@project, goal: goal),
            alert: "Please provide a feature description."
          return
        end
        create_feature_run_and_redirect(
          feature_description: feature_description,
          on_error_path: new_project_agent_run_path(@project, goal: goal),
          priority_tier: priority_tier
        )
      else
        source_pr_number = resolve_pull_request
        unless issue || custom_prompt || source_pr_number || work_item || (goal == "lid_planning" && plan_docs.present?)
          redirect_to new_project_agent_run_path(@project, goal: goal),
            alert: "Please select an issue, provide a custom prompt, or select a pull request."
          return
        end

        if goal == "create_pr" && issue && source_pr_number.blank?
          if (paid_pr = issue.associated_paid_pull_request)
            redirect_to new_project_agent_run_path(@project, goal: goal),
              alert: "Paid already opened PR ##{paid_pr.github_number} for this issue. Start a run on the PR instead."
            return
          end
        end

        # @spec UNIFIED-WORK-ITEMS-005
        # Non-GitHub ticket content is admitted and assembled through the
        # unified trust boundary before it is persisted on the run.
        custom_prompt ||= WorkItems::BuildRunPrompt.call(work_item:, project: @project) if work_item

        create_run_and_redirect(
          on_error_path: new_project_agent_run_path(@project, goal: goal),
          issue: issue,
          work_item: work_item,
          custom_prompt: custom_prompt,
          source_pull_request_number: source_pr_number,
          goal: goal,
          priority_tier: priority_tier,
          blocked_by_issue_ids: blocked_by_issue_ids,
          plan_docs: plan_docs
        )
      end
    rescue Automation::ManualStart::Plan::Error, InvalidManualModelError => error
      redirect_to new_project_agent_run_path(@project, goal: goal), alert: error.message
    rescue InvalidManualGoalError => error
      redirect_to new_project_agent_run_path(@project, goal: params[:goal]), alert: error.message
    end

    def quick_create
      authorize @project, :run_agent?
      @requested_model = manual_model_request

      issue = resolve_issue
      source_pr_number = resolve_pull_request

      unless issue || source_pr_number
        redirect_to project_path(@project),
          alert: "Please select an issue or pull request."
        return
      end

      if phase_model_governed?
        redirect_to new_project_agent_run_path(
          @project, goal: "create_pr", issue_id: issue&.id, pull_request_id: params[:pull_request_id]
        )
        return
      end

      if (paid_pr = issue&.associated_paid_pull_request)
        redirect_to project_path(@project),
          alert: "Paid already opened PR ##{paid_pr.github_number} for this issue. Quick run on the PR instead."
        return
      end

      create_run_and_redirect(
        on_error_path: project_path(@project),
        issue: issue,
        runner_identifier: settings_owner&.settings&.default_runner_identifier_for_goal("create_pr"),
        goal: "create_pr",
        source_pull_request_number: source_pr_number
      )
    rescue InvalidManualModelError => error
      redirect_to project_path(@project), alert: error.message
    end

    # @spec PROJECT-READINESS-007
    def bootstrap_readiness
      authorize @project, :run_agent?
      run = Projects::Readiness::Bootstrap.call(project: @project, user: current_user)
      audit_event("agent_run.created", metadata: { agent_run_id: run.id, project_name: @project.name, goal: run.goal })
      redirect_to project_agent_run_path(@project, run), notice: "Bootstrap run queued. It will start automatically when a slot opens."
    rescue Projects::Readiness::Bootstrap::NotReadyError,
           Projects::Readiness::Bootstrap::ActiveRunError,
           Projects::Readiness::Bootstrap::BudgetExceededError => error
      redirect_to inbox_path, alert: error.message
    rescue Projects::Readiness::Bootstrap::NoRunnableRunnerError => error
      redirect_to inbox_path, alert: error.message, flash: { runner_setup_required: true }
    end

    # @spec QUEUE-TIER-008
    def bump_priority
      authorize @project, :run_agent?

      pr = resolve_pull_request_record
      unless pr
        redirect_to project_path(@project), alert: "Please select a pull request."
        return
      end

      run = @project.agent_runs
        .where(source_pull_request_number: pr.github_number, trigger_type: "automatic", goal: "create_pr")
        .where(status: "queued", temporal_workflow_id: nil)
        .order(:created_at, :id)
        .first

      unless run && AgentRuns::PrioritizeCodingRetry.call(agent_run: run, actor: current_user)
        redirect_to project_path(@project), alert: "No queued auto-continue runs for this pull request."
        return
      end

      @project.broadcast_pull_requests_update

      redirect_to project_path(@project), notice: "Priority requested for PR ##{pr.github_number}."
    end

    # @spec QUEUE-TIER-010
    def prioritize_first_implementation
      authorize @project, :run_agent?

      unless ActiveModel::Type::Boolean.new.cast(params[:confirmed])
        redirect_to project_path(@project), alert: "Explicit confirmation is required to request priority."
        return
      end

      run = @project.agent_runs.find_by(id: params[:agent_run_id])
      unless run && AgentRuns::PrioritizeFirstImplementation.call(agent_run: run, actor: current_user)
        redirect_to project_path(@project), alert: "That first implementation is no longer eligible for priority."
        return
      end

      redirect_to project_agent_run_path(@project, run), notice: "Priority requested for this first implementation."
    end

    # Deliberate continuation of an issue stalled behind terminal closeout
    # evidence: persists the scoped authorization (actor, reason, evidence
    # generation) and queues exactly one run. Mirrors the OPERATOR-INBOX
    # recovery-action shape (authorize :run_agent?, service result → flash,
    # safe_return_target redirect).
    # @spec PARTIAL-CLOSEOUT-007
    def request_continuation
      authorize @project, :run_agent?

      issue = resolve_issue
      unless issue
        redirect_to safe_return_target || dashboard_path, alert: "Please select an issue."
        return
      end

      result = Issues::RequestContinuation.call(issue: issue, actor: current_user, reason: params[:reason])
      redirect_to safe_return_target || dashboard_path, **closeout_flash(result, "Continuation queued.")
    end

    # Queues a bounded, report-only assessment. This has the same admission
    # guards as a continuation but never authorizes implementation work.
    # @spec PARTIAL-CLOSEOUT-027
    def request_acceptance_audit
      authorize @project, :run_agent?

      issue = resolve_issue
      unless issue
        redirect_to safe_return_target || dashboard_path, alert: "Please select an issue."
        return
      end

      result = Issues::RequestAcceptanceAudit.call(issue:, actor: current_user)
      redirect_to safe_return_target || dashboard_path, **closeout_flash(result, "Acceptance audit queued.")
    end

    # @spec LAYERED-VERIFY-010 @spec LAYERED-VERIFY-013 @spec LAYERED-VERIFY-014
    def request_layered_verification_audit
      authorize @project, :manage_issues?
      tool = Tools::RequestLayeredVerificationAudit.new(user: current_user, session: nil)
      preview = tool.dispatch(
        project_id: @project.id, obligation_ids: params[:obligation_ids], target_revision: params[:target_revision],
        budget: layered_verification_budget_params, selections: layered_verification_selection_params
      )
      unless ActiveModel::Type::Boolean.new.cast(params[:confirmed])
        respond_to do |format|
          format.html do
            @audit_preview = preview
            render :request_layered_verification_audit
          end
          format.json { render json: preview }
        end
        return
      end

      result = tool.resolve_confirmation(decision: :approve, pending_result: preview)
      redirect_to project_agent_run_path(@project, result[:id]), notice: "Verification audit queued."
    rescue LayeredVerification::AuditAccess::FeatureDisabledError,
           LayeredVerification::AuditAccess::UnauthorizedError,
           LayeredVerification::Audits::Request::EmptyScopeError,
           LayeredVerification::Audits::Request::InvalidBudgetError,
           LayeredVerification::Audits::Request::InvalidTargetRevisionError,
           LayeredVerification::Audits::Request::DuplicateAuditError,
           ActiveRecord::RecordInvalid,
           ArgumentError => error
      redirect_to project_path(@project), alert: error.message
    end

    # Starts a reviewed recipe against a fresh pinned run; the resulting run
    # detail provides progress and cancellation, and this action provides retry.
    # @spec PARTIAL-CLOSEOUT-032 PARTIAL-CLOSEOUT-050
    def validate_technical_prerequisite
      authorize @project, :run_agent?

      source_run = @project.agent_runs.find_by(id: params[:source_run_id])
      requirement = PreCommitRequirement.resolve(project: @project, user: current_user)
        .find { |candidate| candidate.id == params[:requirement_id].to_i }
      unless source_run&.issue_id == params[:issue_id].to_i && requirement
        redirect_to safe_return_target || dashboard_path, alert: "Select a pinned run and enabled validation recipe."
        return
      end

      selected_tool_name = nil
      if params[:criterion].present?
        assessment = PartialCloseouts::Assessment.call(source_run.issue)
        action = TechnicalPrerequisites::InboxActions.call(
          project: @project, actor: current_user, assessment:, source_run:
        ).find do |candidate|
          candidate.ready? && candidate.requirement.id == requirement.id &&
            candidate.criterion["criterion"] == params[:criterion]
        end
        unless action
          redirect_to safe_return_target || dashboard_path,
            alert: "This validation action is no longer prepared for the current acceptance assessment. Run a fresh audit."
          return
        end
        selected_tool_name = action.criterion["validation_tool_name"] if action.criterion["validation_kind"] == "tool_sidecar"
      end

      result = TechnicalPrerequisites::StartValidation.call(source_run:, requirement:, actor: current_user,
        criterion: params[:criterion].presence, tool_name: selected_tool_name,
        authorization_id: action&.criterion&.fetch("technical_authorization_id", nil))
      if result.success?
        redirect_to project_agent_run_path(@project, result.agent_run), notice: result.message
      else
        redirect_to safe_return_target || dashboard_path, alert: result.message
      end
    rescue ActiveRecord::RecordInvalid => e
      redirect_to safe_return_target || dashboard_path, alert: e.message
    rescue ActiveRecord::RecordNotUnique
      redirect_to safe_return_target || dashboard_path,
        alert: "A prerequisite validation is already in progress for this issue."
    end

    # @spec PARTIAL-CLOSEOUT-072
    def validate_local_snapshot
      authorize @project, :run_agent?

      issue = @project.issues.find_by(id: params[:issue_id])
      requirement = PreCommitRequirement.resolve(project: @project, user: current_user)
        .find { |candidate| candidate.id == params[:requirement_id].to_i }
      unless issue && requirement
        redirect_to safe_return_target || dashboard_path, alert: "Select an issue and enabled validation recipe."
        return
      end

      result = TechnicalPrerequisites::StartLocalSnapshotValidation.call(
        project: @project, issue:, actor: current_user, requirement:,
        parent_revision: params[:parent_revision], patch: params[:patch], patch_sha256: params[:patch_sha256],
        criterion: params[:criterion], prepared_image_id: params[:prepared_image_id]
      )
      if result.success?
        redirect_to project_agent_run_path(@project, result.agent_run), notice: result.message
      else
        redirect_to safe_return_target || dashboard_path, alert: result.message
      end
    rescue ActiveRecord::RecordInvalid => e
      redirect_to safe_return_target || dashboard_path, alert: e.message
    rescue ActiveRecord::RecordNotUnique
      redirect_to safe_return_target || dashboard_path,
        alert: "A prerequisite validation is already in progress for this issue."
    end

    # Records the operator's attestation that the recorded closeout evidence
    # completes the issue (evidence-gated; see Issues::ResolveCloseout).
    # @spec PARTIAL-CLOSEOUT-007
    def resolve_closeout
      authorize @project, :run_agent?

      issue = resolve_issue
      unless issue
        redirect_to safe_return_target || dashboard_path, alert: "Please select an issue."
        return
      end

      result = Issues::ResolveCloseout.call(issue: issue, actor: current_user, reason: params[:reason])
      redirect_to safe_return_target || dashboard_path, **closeout_flash(result, "Issue closed on GitHub.")
    end

    # Links a prerequisite to a stalled partial-closeout issue from the Inbox
    # pane: appends the dependency wording on GitHub and refreshes the local
    # dependency records without waiting for the next sync (#4189).
    # @spec PARTIAL-CLOSEOUT-016
    def link_prerequisite
      authorize @project, :run_agent?

      issue = resolve_issue
      unless issue
        redirect_to safe_return_target || dashboard_path, alert: "Please select an issue."
        return
      end

      result = Issues::LinkPrerequisite.call(issue: issue, actor: current_user, depends_on: params[:depends_on])
      redirect_to safe_return_target || dashboard_path, **prerequisite_flash(result)
    end

    # @spec PR-ESCALATION-014 @spec PR-ESCALATION-015 @spec PR-ESCALATION-017
    # @spec OPERATOR-INBOX-002C
    def unblock_escalation
      authorize @project, :run_agent?

      pr = resolve_pull_request_record
      unless pr
        redirect_to safe_return_target || dashboard_path, alert: "Please select a pull request."
        return
      end

      result = PullRequests::Unblock.call(pull_request: pr, actor: current_user)
      @project.broadcast_pull_requests_update if result.success?

      redirect_to safe_return_target || dashboard_path, **unblock_flash(result, pr)
    end

    # manual_review only clears when an explicit operator-triggered run
    # resumes work (ISSUE-ENHANCEMENT-011) — unlike unblock_escalation, this
    # queues a fresh manual enhance_issue run rather than just clearing state,
    # since a queued run is what actually resumes the enhancement work. The
    # queue-time state flip (resume_issue_from_manual_review) removes the
    # inbox entry as soon as the run is queued, so the item leaves the lane
    # immediately instead of surviving the whole queue wait; re-entry
    # producers (parse failure, round limit, needs_input) bring it back if
    # the resumed work still needs a human decision.
    # @spec ISSUE-ENHANCEMENT-011 @spec OPERATOR-INBOX-002D @spec OPERATOR-INBOX-002L
    def resume_manual_review
      authorize @project, :run_agent?

      issue = resolve_manual_review_issue
      unless issue
        redirect_to safe_return_target || dashboard_path, alert: manual_review_issue_missing_alert
        return
      end

      recovery = Inbox::ManualReviewRecovery.call(issue:)
      unless recovery.enhancement?
        redirect_to safe_return_target || dashboard_path,
          alert: "This manual-review hold requires #{recovery.kind.to_s.humanize.downcase} recovery, not an enhancement retry."
        return
      end

      create_enhance_issue_runs_and_redirect(
        issue_ids: [ issue.id ],
        on_error_path: safe_return_target || dashboard_path,
        success_path: safe_return_target || dashboard_path,
        custom_prompt: nil,
        goal: "enhance_issue",
        priority_tier: nil,
        exclusive_issue_recovery: true
      )
    end

    # @spec ISSUE-REOPEN-REVIEW-005 @spec OPERATOR-INBOX-002L
    def resolve_reopen_review
      authorize @project, :run_agent?

      issue = resolve_manual_review_issue
      unless issue
        redirect_to safe_return_target || dashboard_path, alert: manual_review_issue_missing_alert
        return
      end

      result = Issues::ResolveReopenReview.call(
        issue:, actor: current_user, reason: params[:reason], revision: params[:revision]
      )
      redirect_to safe_return_target || dashboard_path, **(result.success? ? { notice: result.message } : { alert: result.message })
    end

    # A scanner-confirmed recurrence (`verification_failed`) is the one
    # scanner hold that is an operator decision rather than a wait for the
    # automatic verifier: it queues one new create_pr run, scoped exactly
    # like resume_manual_review's enhancement retry. `verification_blocked`
    # (still pending/insufficient evidence) is refused here because
    # SecurityAlerts::VerifyMergedRemediationAttempts already revisits it on
    # the next scan (EAGER-QUEUE-013); a competing manually-triggered fix PR
    # would race that verifier.
    # @spec OPERATOR-INBOX-002L
    def authorize_scanner_remediation
      authorize @project, :run_agent?

      issue = resolve_manual_review_issue
      unless issue
        redirect_to safe_return_target || dashboard_path, alert: manual_review_issue_missing_alert
        return
      end

      recovery = Inbox::ManualReviewRecovery.call(issue:)
      unless recovery.authorize_new_remediation?
        redirect_to safe_return_target || dashboard_path,
          alert: "This manual-review hold has no scanner-confirmed recurrence to authorize new remediation for."
        return
      end

      create_enhance_issue_runs_and_redirect(
        issue_ids: [ issue.id ],
        on_error_path: safe_return_target || dashboard_path,
        success_path: safe_return_target || dashboard_path,
        custom_prompt: nil,
        goal: "create_pr",
        priority_tier: nil,
        run_label: "scanner remediation",
        exclusive_issue_recovery: true
      )
    end

    # Operator-driven counterpart to
    # RunAgentActivity#clear_issue_runner_retry_abandonment: clears
    # runner_retry_abandoned_at / runner_retry_abandon_reason so the issue
    # leaves the retry_limited inbox lane and re-enters auto-pick. Mirrors
    # Issue#clear_runner_retry_abandonment! (audit-logged via the issue
    # itself); the surrounding controller layer also emits its own
    # audit_event so the operator action is visible alongside the model
    # log line.
    #
    # No run is queued here — the inbox-scoped button is the "re-enable"
    # shape (preferred for Push Blocked, the safer retry-cap fallback),
    # not the run-resuming shape resume_manual_review plays for
    # manual_review. Operators wanting a fresh run after clearing the
    # flag use the existing "Open project runs" link (or a manual run
    # below the inbox detail).
    # @spec OPERATOR-INBOX-002E
    def clear_retry_abandonment
      authorize @project, :run_agent?

      issue = resolve_retry_abandonment_issue
      unless issue
        redirect_to safe_return_target || dashboard_path, alert: retry_abandonment_issue_missing_alert
        return
      end

      issue.clear_runner_retry_abandonment!(reason: "Cleared by operator from inbox")
      audit_event(
        "issue.retry_abandonment_cleared",
        metadata: { issue_id: issue.id, project_name: @project.name, github_number: issue.github_number }
      )

      redirect_to safe_return_target || dashboard_path,
        notice: "Cleared the retry-cap flag for #{@project.full_name}##{issue.github_number}."
    end

    def toggle_auto_continue_pause
      authorize @project, :run_agent?

      pr = resolve_pull_request_record
      unless pr
        redirect_to project_path(@project), alert: "Please select a pull request."
        return
      end

      pr.update!(auto_continue_paused: !pr.auto_continue_paused)

      if pr.auto_continue_paused?
        @project.agent_runs
          .where(source_pull_request_number: pr.github_number, trigger_type: "automatic", status: "queued")
          .find_each do |run|
            run.with_lock do
              next unless run.status == "queued"
              run.cancel!
            end
          end

        redirect_to project_path(@project), notice: "Auto-continue paused for PR ##{pr.github_number}."
      else
        result = enqueue_resume_run(pr)
        notice = case result
        when :enqueued
          "Auto-continue resumed for PR ##{pr.github_number}. An agent run has been enqueued."
        when :already_active
          "Auto-continue resumed for PR ##{pr.github_number}. An agent run is already queued or in progress."
        else
          "Auto-continue resumed for PR ##{pr.github_number}. A new agent run will be enqueued when a runner is available."
        end
        redirect_to project_path(@project), notice: notice
      end
    end

    def diagnose_error
      authorize @agent_run

      unless @agent_run.finished?
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Only finished runs can be diagnosed."
        return
      end

      unless @agent_run.error_message.present?
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Only runs with errors can be diagnosed."
        return
      end

      @agent_run.with_lock do
        case @agent_run.diagnosis_status
        when "in_progress", "processing"
          redirect_to project_agent_run_path(@project, @agent_run),
            alert: "Diagnosis is already in progress."
          return
        when "completed"
          redirect_to project_agent_run_path(@project, @agent_run),
            notice: "Diagnosis has already been completed."
          return
        end

        @agent_run.update!(diagnosis_status: "in_progress")
      end

      @agent_run.project.broadcast_agent_run_detail_update(@agent_run)
      DiagnoseErrorJob.perform_later(@agent_run.id)

      redirect_to project_agent_run_path(@project, @agent_run),
        notice: "Error diagnosis started. You'll see the result shortly."
    end

    def resume
      authorize @agent_run
      redirect_target = safe_return_target || project_agent_run_path(@project, @agent_run)

      unless @agent_run.paused?
        redirect_to redirect_target,
          alert: "Only paused runs can be resumed."
        return
      end

      begin
        cancel_in_flight_execution_for_resume!
      rescue StandardError => e
        Rails.logger.error(
          message: "agent_execution.resume_cancel_failed",
          agent_run_id: @agent_run.id,
          error_class: e.class.name,
          error_message: e.message
        )
        redirect_to redirect_target,
          alert: "Unable to resume until the previous execution is cancelled. Please try again."
        return
      end

      resumed = @agent_run.resume!(decision_point: "manual_resume")
      unless resumed
        redirect_to redirect_target,
          alert: "The agent run state changed and could not be resumed."
        return
      end

      audit_event("agent_run.resumed", metadata: { agent_run_id: @agent_run.id, project_name: @project.name })

      ProcessRunQueueJob.perform_later

      redirect_to redirect_target,
        notice: "Agent run resumed and re-queued."
    rescue ActiveRecord::RecordNotUnique
      redirect_to redirect_target,
        alert: "Another agent run is already queued or in progress for this target."
    end

    def retry_source_closure # @spec PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-065 PARTIAL-CLOSEOUT-066
      authorize @agent_run, :retry?
      unless @agent_run.waiting_recovery?
        redirect_to project_agent_run_path(@project, @agent_run), alert: "This run is not waiting for source-closure recovery."
        return
      end

      result = PartialCloseouts::RequestSourceClosureRecovery.call(agent_run: @agent_run, actor: current_user,
        boundary: "ui", expected_revision: params[:observed_revision].to_s)
      if result.not_waiting?
        redirect_to project_agent_run_path(@project, @agent_run), alert: "This run is not waiting for source-closure recovery."
        return
      end
      if result.enqueue_failed?
        redirect_to project_agent_run_path(@project, @agent_run), alert: "Source-closure recovery could not be queued. Please try again."
        return
      end
      if result.not_admitted?
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Source-closure recovery was not admitted: #{result.reason.to_s.humanize}."
        return
      end
      if result.queued_without_audit?
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Source-closure recovery was queued, but its audit record could not be saved. Do not retry the request."
        return
      end
      redirect_to project_agent_run_path(@project, @agent_run), notice: "Source-closure recovery was queued without rerunning coding."
    end

    # @spec AUTO-MERGE-011
    def reassess_conflict_repair_scope
      authorize @agent_run, :retry?
      unless ConflictRepairs::ReassessScope.reassessable_producer?(@agent_run)
        redirect_to project_agent_run_path(@project, @agent_run), alert: "This run is not an immutable failed automatic conflict-repair artifact."
        return
      end

      job = ReassessConflictRepairScopeJob.perform_later(@agent_run.id, requested_by_id: current_user.id)
      unless job && job.successfully_enqueued?
        redirect_to project_agent_run_path(@project, @agent_run), alert: "Scope reassessment could not be queued. Please try again."
        return
      end
      audit_event("agent_run.conflict_repair_scope_reassessment_requested", metadata: { agent_run_id: @agent_run.id, project_name: @project.name })
      redirect_to project_agent_run_path(@project, @agent_run), notice: "Conflict-repair scope reassessment was queued without rerunning coding."
    end

    # Lets a project owner delegate one bounded fresh attempt for this
    # run's issue after a time-limit stop (#6532). Distinct from the
    # ordinary #retry action: it is restricted to the owner role and only
    # succeeds when no recoverable work, active owner, explicit stop, or
    # exhausted budget blocks it.
    # @spec TIME-LIMIT-RECOVERY-001
    def grant_time_limit_recovery
      authorize @agent_run, :grant_time_limit_recovery?

      unless @agent_run.issue
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Time-limit recovery requires an issue-attached run."
        return
      end

      result = AgentRuns::GrantTimeLimitRecovery.call(issue: @agent_run.issue, agent_run: @agent_run, actor: current_user)
      if result.granted?
        audit_event("agent_run.time_limit_recovery_granted",
          metadata: { agent_run_id: result.grant.agent_run_id, successor_agent_run_id: result.grant.successor_agent_run_id,
                      project_name: @project.name })
        redirect_to project_agent_run_path(@project, result.grant.successor_agent_run),
          notice: "Granted one fresh attempt as a time-limit recovery of run ##{result.grant.agent_run_id}."
      else
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Time-limit recovery was not granted: #{result.reason.to_s.humanize}."
      end
    rescue ActiveRecord::RecordNotUnique
      redirect_to project_agent_run_path(@project, @agent_run),
        alert: "An agent run is already queued or in progress for this issue."
    end

    def terminate
      authorize @agent_run

      terminated = false

      @agent_run.with_lock do
        @agent_run.reload

        unless @agent_run.paused?
          redirect_to project_agent_run_path(@project, @agent_run),
            alert: "The agent run state changed and could not be terminated."
          return
        end

        guardrail_type = termination_guardrail_type(@agent_run)
        @agent_run.update!(
          status: "cancelled",
          completed_at: Time.current,
          paused_at: nil,
          error_message: "Terminated after guardrail violation: #{guardrail_type}",
          duration_seconds: @agent_run.duration
        )
        terminated = true
      end

      if terminated
        audit_event("agent_run.terminated", metadata: { agent_run_id: @agent_run.id, project_name: @project.name })
        begin
          AgentRuns::Cancel.call(agent_run: @agent_run, skip_status_update: true)
        rescue StandardError => e
          Rails.logger.error(
            message: "agent_execution.terminate_cleanup_failed",
            agent_run_id: @agent_run.id,
            error_class: e.class.name,
            error_message: e.message
          )
        end
      end

      redirect_to project_agent_run_path(@project, @agent_run),
        notice: "Agent run terminated."
    end

    # @spec LAYERED-VERIFY-011 @spec LAYERED-VERIFY-013
    def retry
      authorize @agent_run

      if @agent_run.bootstrap_readiness_goal?
        redirect_to inbox_path,
          alert: "Bootstrap attempts must be started again from the project setup Inbox entry."
        return
      end

      if @agent_run.layered_verification_goal?
        resume_layered_verification_run
        return
      end

      if @agent_run.technical_prerequisite_validation_goal?
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Technical-prerequisite validations must be started again from their dedicated Inbox action."
        return
      end

      unless @agent_run.finished?
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Only finished runs can be retried."
        return
      end

      if @agent_run.recoverable_rate_limited?
        redirect_to project_agent_run_path(@project, @agent_run), alert: "This run is already scheduled to resume when capacity becomes available."
        return
      end

      if @agent_run.selected_runner_only? && @agent_run.runner.nil? && params[:runner].blank?
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "The selected runner no longer exists. Choose a replacement runner to retry."
        return
      end

      agent_type = retry_agent_type_for(@agent_run)
      if agent_type.nil?
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "The selected runner is not available for retries."
        return
      end

      retry_runner = if params[:runner].present?
        configured_runner_for_retry(params[:runner])
      else
        @agent_run.runner || current_retry_runner_for(@agent_run)
      end

      host_attributes = retry_container_host_attributes(runner: retry_runner)
      new_run = AgentRun.transaction do
        @agent_run.issue&.lock!
        @agent_run.lock!
        next unless @agent_run.finished? && !@agent_run.retried? && !@agent_run.recoverable_rate_limited?
        next if superseded_review_retry?

        create_manual_retry(agent_type, retry_runner, host_attributes)
      end
      unless new_run
        redirect_to project_agent_run_path(@project, @agent_run), alert: "A newer run already exists or this run is no longer finished. Review its status before retrying."
        return
      end

      audit_event("agent_run.retried",
        metadata: { agent_run_id: @agent_run.id, new_agent_run_id: new_run.id, project_name: @project.name })

      ProcessRunQueueJob.perform_later

      redirect_to project_agent_run_path(@project, new_run),
        notice: "Agent run queued as a retry of run ##{@agent_run.id}."
    rescue ActiveRecord::RecordNotUnique => e
      log_failed_retry_decision(
        decision_point: "manual_retry",
        signals: {
          selected_agent_type: agent_type,
          selected_runner: retry_runner&.routing_key || retry_runner&.runner_key
        },
        error: e
      )
      alert = if (e.cause&.message || e.message).include?("proxy_token")
        "An unexpected error occurred. Please try again."
      else
        "An agent run is already queued or in progress for this issue."
      end
      redirect_to project_agent_run_path(@project, @agent_run), alert: alert
    rescue InvalidDockerHostSelectionError => e
      redirect_to project_agent_run_path(@project, @agent_run), alert: e.message
    end

    def create_manual_retry(agent_type, retry_runner, host_attributes)
      new_run = AgentRun.create!(
        project: @project,
        issue: @agent_run.issue,
        initiating_user: current_user,
        runner: params[:runner].present? ? retry_runner : @agent_run.fresh_queue_selection_attributes[:runner],
        agent_type: agent_type,
        custom_prompt: prompt_for_retry(@agent_run),
        source_pull_request_number: @agent_run.source_pull_request_number,
        goal: @agent_run.goal,
        # @spec REVIEW-DEPTH-006 — carry the original run's review_depth
        # snapshot forward so a retry cannot revert review depth
        # mid-review-loop when the project preset changed after the
        # original run was queued.
        review_depth_snapshot: @agent_run.review_depth_snapshot,
        tdd_phase: @agent_run.tdd_phase,
        reconciliation: Issues::NoProgressCreatePrHold.release_fact_for(@agent_run.issue),
        # @spec MAINT-015 — retries preserve the maintenance context snapshot.
        **@agent_run.maintenance_context_attributes,
        **host_attributes,
        trigger_type: "manual",
        status: "queued"
      )

      @agent_run.retry!(
        decision_point: "manual_retry",
        signals: {
          selected_agent_type: agent_type,
          selected_runner: retry_runner&.routing_key || retry_runner&.runner_key
        },
        result: { new_agent_run_id: new_run.id }
      )

      new_run
    end
    private :create_manual_retry

    # The dedicated retry/resume entry point for layered-verification runs: an
    # interrupted run is re-admitted through the freshness, authorization, and
    # budget checks before a successor dispatches; a completed run is rejected
    # because a fresh audit request is the entry point for new work.
    # @spec LAYERED-VERIFY-020
    def resume_layered_verification_run
      new_run = LayeredVerification::Audits::Resume.call(agent_run: @agent_run, user: current_user)
      impact = new_run.external_metadata.dig("layered_verification", "impact")

      @agent_run.retry!(
        decision_point: "layered_verification_resume",
        signals: { goal: @agent_run.goal, reusable_check_results: impact.fetch("reused_check_result_ids").size,
                   invalidated_check_results: impact.fetch("invalidated_check_result_ids").size },
        result: { new_agent_run_id: new_run.id }
      )
      audit_event("agent_run.retried",
        metadata: { agent_run_id: @agent_run.id, new_agent_run_id: new_run.id, project_name: @project.name })

      redirect_to project_agent_run_path(@project, new_run),
        notice: "Agent run queued as a resume of run ##{@agent_run.id}."
    rescue LayeredVerification::AuditAccess::FeatureDisabledError,
           LayeredVerification::AuditAccess::UnauthorizedError,
           LayeredVerification::Audits::Request::DuplicateAuditError,
           LayeredVerification::Audits::Request::InvalidBudgetError,
           ActiveRecord::RecordInvalid,
           ArgumentError,
           KeyError => error
      redirect_to project_agent_run_path(@project, @agent_run), alert: error.message
    end

    # @spec LAYERED-VERIFY-011 @spec LAYERED-VERIFY-013
    def refresh_auth
      authorize @agent_run

      if @agent_run.layered_verification_goal?
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Layered-verification runs must be started again from their dedicated entry point."
        return
      end

      unless @agent_run.auth_expired?
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Only runs with expired authentication can be re-authenticated."
        return
      end

      token = (request.POST["auth_token"].presence || request.POST["auth_code"])&.strip
      if token.blank?
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Please provide an authentication token."
        return
      end

      provider = @agent_run.auth_provider.presence&.to_sym
      if provider.nil?
        Rails.logger.error(
          message: "agent_execution.missing_auth_provider",
          agent_run_id: @agent_run.id,
          agent_type: @agent_run.agent_type
        )
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Unable to determine authentication runner for this run."
        return
      end

      unless AgentHarness.respond_to?(:refresh_auth)
        Rails.logger.error(
          message: "agent_execution.refresh_auth_unsupported",
          agent_run_id: @agent_run.id
        )
        redirect_to project_agent_run_path(@project, @agent_run),
          alert: "Re-authentication is not supported for this agent."
        return
      end

      AgentHarness.refresh_auth(provider, token: token)

      new_run = AgentRun.create!(
        project: @project,
        issue: @agent_run.issue,
        initiating_user: current_user,
        runner: @agent_run.fresh_queue_selection_attributes[:runner],
        agent_type: @agent_run.agent_type,
        custom_prompt: prompt_for_retry(@agent_run),
        source_pull_request_number: @agent_run.source_pull_request_number,
        goal: @agent_run.goal,
        # @spec REVIEW-DEPTH-006 — carry the original run's review_depth
        # snapshot forward so a refresh-auth retry cannot revert review
        # depth mid-review-loop when the project preset changed after the
        # original run was queued.
        review_depth_snapshot: @agent_run.review_depth_snapshot,
        tdd_phase: @agent_run.tdd_phase,
        # @spec MAINT-015 — retries preserve the maintenance context snapshot.
        **@agent_run.maintenance_context_attributes,
        **retry_container_host_attributes(runner: @agent_run.runner),
        trigger_type: "manual",
        status: "queued"
      )
      @agent_run.retry!(
        decision_point: "refresh_auth_retry",
        signals: { auth_provider: provider.to_s },
        result: { new_agent_run_id: new_run.id }
      )
      ProcessRunQueueJob.perform_later

      redirect_to project_agent_run_path(@project, new_run),
        notice: "Authentication refreshed. Agent run queued for retry."
    # Catch all harness errors (including AuthenticationError, which is a
    # subclass of Error) so this works even when the shim hasn't loaded yet.
    rescue AgentHarness::Error => e
      log_failed_retry_decision(
        decision_point: "refresh_auth_retry",
        signals: { auth_provider: provider&.to_s },
        error: e
      )
      Rails.logger.error(
        message: "agent_execution.refresh_auth_failed",
        agent_run_id: @agent_run.id,
        error_class: e.class.name,
        error_message: e.message
      )
      redirect_to project_agent_run_path(@project, @agent_run),
        alert: "Re-authentication failed: #{e.message}"
    rescue NotImplementedError => e
      log_failed_retry_decision(
        decision_point: "refresh_auth_retry",
        signals: { auth_provider: @agent_run.auth_provider },
        error: e
      )
      Rails.logger.error(
        message: "agent_execution.refresh_auth_unavailable",
        agent_run_id: @agent_run.id,
        provider: @agent_run.auth_provider,
        error_class: e.class.name,
        error_message: e.message
      )
      redirect_to project_agent_run_path(@project, @agent_run),
        alert: "Re-authentication is not supported for this runner."
    rescue ActiveRecord::RecordNotUnique => e
      log_failed_retry_decision(
        decision_point: "refresh_auth_retry",
        signals: { auth_provider: @agent_run.auth_provider },
        error: e
      )
      alert = if (e.cause&.message || e.message).include?("proxy_token")
        "An unexpected error occurred. Please try again."
      else
        "An agent run is already queued or in progress for this issue."
      end
      redirect_to project_agent_run_path(@project, @agent_run), alert: alert
    rescue InvalidDockerHostSelectionError => e
      redirect_to project_agent_run_path(@project, @agent_run), alert: e.message
    end

    private

    def layered_verification_budget_params
      params.fetch(:budget, ActionController::Parameters.new).permit(:max_minutes).to_h
    end

    def layered_verification_selection_params
      raw = params.fetch(:selections, ActionController::Parameters.new)
      raw.each_key.to_h do |obligation_id|
        permitted = raw.require(obligation_id).permit(
          :fit, selected_checks: [], exclusions: [], required_inputs: [], assumptions: [],
          residual_gaps: [], resource_expectations: {}
        )
        [ obligation_id, permitted.to_h ]
      end
    end

    # A manual retry here would restart review-thread coding against a
    # superseded assessment: a newer focused run already covers the feedback.
    # @spec FOCUSED-RUN-021
    def superseded_review_retry?
      return false unless @agent_run.status == "no_output" && @agent_run.source_pull_request_number.present?
      return false unless @agent_run.external_metadata.key?(ReviewThreads::FollowupAssessment::KEY)

      history = AgentRun.pr_history_scope(project: @project, issue: @agent_run.issue,
        pr_number: @agent_run.source_pull_request_number)
      ReviewThreads::FollowupAssessment.superseded?(@agent_run, history:)
    end

    # Clear auto-generated prompts on retry so PreparePrPromptActivity rebuilds
    # them with current state (service containers, CI status, review threads).
    # Any prepare_pr_prompt phase in the "prompt" phase group—completed or
    # failed—means the prompt was auto-generated, so we clear it regardless of
    # phase status. User-supplied prompts (no such prepare_pr_prompt phase) are
    # preserved as-is.
    def prompt_for_retry(agent_run)
      if agent_run.agent_run_phases.exists?(phase_key: "prepare_pr_prompt", phase_group: "prompt")
        nil
      else
        agent_run.custom_prompt
      end
    end

    def set_project
      @project = policy_scope(Project).find(params[:project_id])
    end

    def set_agent_run
      @agent_run = @project.agent_runs.find(params[:id])
    end

    def resolve_issue
      return nil if params[:issue_id].blank?

      @project.issues.find(params[:issue_id])
    end

    # A unified work item is a valid manual run source while the rollout guard
    # is enabled for this project; otherwise it is ignored so existing GitHub
    # issue behavior is unchanged. GitHub-provider tickets are also ignored:
    # their content stays behind the existing GitHub-user allowlist and
    # `issue.trusted?` gate on the GitHub issue flow, never the unified
    # work-item prompt path.
    # @spec UNIFIED-WORK-ITEMS-005 UNIFIED-WORK-ITEMS-009
    def resolve_work_item
      return nil if params[:work_item_id].blank?
      return nil unless Automation::Providers::UnifiedWorkItemsRolloutGuard.enabled?(@project)

      work_item = @project.work_items.find(params[:work_item_id])
      work_item.github? ? nil : work_item
    rescue ActiveRecord::RecordNotFound
      nil
    end

    def closeout_flash(result, success_message)
      result.success? ? { notice: success_message } : { alert: result.message }
    end

    def prerequisite_flash(result)
      if result.success?
        { notice: "Linked ##{result.prerequisite_number} as a prerequisite and refreshed local records. " \
                  "A project sync is only required after body edits made directly on GitHub." }
      else
        { alert: result.message }
      end
    end

    def resolve_priority_tier
      tier = params[:priority_tier].presence
      tier if Project::PRIORITY_TIERS.include?(tier)
    end

    # @spec AUTOMATION-PHASES-010
    def load_manual_start_plan(goal)
      plan = manual_start_plan(goal:)
      plan&.call
    rescue Automation::ManualStart::Plan::Error
      plan = default_manual_start_plan(goal)
      plan&.call
    ensure
      @manual_start_plan = plan
      @continuation_endpoints = plan&.endpoints || []
      @effective_policy_notice = plan&.notice
    end

    # @spec AUTOMATION-PHASES-010 @spec AUTOMATION-PHASES-011 — selection_summary
    # names the endpoint under review even when the changed policy permits no
    # later phase, matching the form's own notice.
    def updated_policy_alert(plan)
      "This project's automation settings changed since you opened this form. " \
        "Review the updated automation notice and submit again. #{plan.notice.selection_summary}"
    end

    def resolve_blocked_by_issue_ids
      Array(params[:blocked_by_issue_ids]).filter_map { |id| Integer(id, exception: false) }.select(&:positive?)
    end

    def resolve_plan_docs
      Array(params[:plan_docs]).filter_map do |doc|
        next unless doc.respond_to?(:[])

        name = doc["name"]
        { "name" => name.to_s } if name.present?
      end
    end

    def apply_priority_label(issue, tier)
      label_name = @project.priority_label_for(tier)
      return if label_name.blank?

      current_labels = Array(issue.labels)
      return if current_labels.include?(label_name)

      stale_priority_labels = current_labels & @project.priority_label_names
      new_labels = (current_labels - stale_priority_labels) + [ label_name ]
      issue.update!(labels: new_labels)

      [ label_name, stale_priority_labels ]
    end

    def sync_priority_label_to_github(issue, label_name, stale_labels)
      return unless issue.github_number

      client = @project.client
      stale_labels.each do |old_label|
        client.remove_label_from_issue(@project.full_name, issue.github_number, old_label)
      rescue GithubClient::Error => e
        Rails.logger.warn(
          message: "agent_execution.remove_priority_label_failed",
          issue_id: issue.id,
          label: old_label,
          error: e.message
        )
      end
      client.add_labels_to_issue(@project.full_name, issue.github_number, [ label_name ])
    rescue GithubClient::Error => e
      Rails.logger.warn(
        message: "agent_execution.sync_priority_label_failed",
        issue_id: issue.id,
        label: label_name,
        error: e.message
      )
    end

    def resolve_pull_request
      return nil if params[:pull_request_id].blank?

      pr = @project.issues.pull_requests_only.find(params[:pull_request_id])
      pr.github_number
    end

    # The blocked-work surface spans every project in the account and the
    # unblock redirects back to it, so the outcome names the repository the
    # same way the listing does — a bare number identifies nothing there.
    # `@project` is the pull request's project: `pr` is resolved through
    # `@project.issues`, and reading it from there costs no further query.
    #
    # Clearing the escalation drops the pull request off that listing, so an
    # operator pause that still holds it has to be named along with the page
    # that can release it — the control does not exist on the dashboard.
    #
    # @spec PR-ESCALATION-022 @spec PR-ESCALATION-023
    def unblock_flash(result, pull_request)
      pr_ref = "#{@project.full_name}##{pull_request.github_number}"

      if result.success?
        return { notice: "PR #{pr_ref} unblocked, but auto-continue is still paused for it — resume it from the project page." } if pull_request.auto_continue_paused?

        return { notice: "PR #{pr_ref} unblocked. Paid picks it up on the next scan." }
      end

      case result.error
      when :not_open
        { alert: "PR #{pr_ref} is no longer open." }
      else
        { alert: "PR #{pr_ref} is not blocked." }
      end
    end

    def resolve_pull_request_record
      return nil if params[:pull_request_id].blank?

      @project.issues.pull_requests_only.find_by(id: params[:pull_request_id])
    end

    def resolve_manual_review_issue
      return nil if params[:issue_id].blank?

      @project.issues.issues_only.find_by(id: params[:issue_id], paid_state: "manual_review")
    end

    # The retry_limited lane carries issues and PRs (the runner-retry-cap
    # path can abandon either), so this resolver does not narrow on
    # is_pull_request — see OPERATOR-INBOX-002E. The runner_retry_abandoned_at gate is what makes
    # the row part of the lane in the first place; matching on it stops a
    # stale click from clearing the flag after the issue left the lane
    # (e.g. via RunAgentActivity#clear_issue_runner_retry_abandonment after
    # a successful automatic run).
    def resolve_retry_abandonment_issue
      return nil if params[:issue_id].blank?

      @project.issues.find_by(id: params[:issue_id]).then do |issue|
        next nil unless issue&.runner_retry_abandoned_at.present?

        issue
      end
    end

    def retry_abandonment_issue_missing_alert
      if params[:issue_id].blank?
        "Please select an issue."
      else
        "This issue is no longer flagged as retry-abandoned."
      end
    end

    # Queuing an operator-triggered enhance run resumes work on a manual_review
    # issue, so the issue leaves the manual-review inbox lane at queue time —
    # the same paid_state CreateAgentRunActivity sets when the run starts —
    # instead of lingering in the lane through the whole queue wait. Model
    # callbacks clear manual_review_started_at/manual_review_reason
    # (ISSUE-ENHANCEMENT-012) and bump the inbox badge cache version.
    # @spec ISSUE-ENHANCEMENT-011 @spec OPERATOR-INBOX-002D
    def resume_issue_from_manual_review(issue)
      return unless issue.paid_state == "manual_review"

      issue.update!(paid_state: "in_progress")
    end

    # A stale page can still render the "Start enhancement run" button after
    # the issue left manual_review (queue-time state flip); that repeat click
    # is the expected path now, so it gets a specific message instead of the
    # generic selection error.
    # @spec OPERATOR-INBOX-002D
    def manual_review_issue_missing_alert
      if params[:issue_id].blank?
        "Please select an issue."
      else
        "This issue is no longer waiting for manual review."
      end
    end

    def cancel_in_flight_execution_for_resume!
      return if @agent_run.temporal_workflow_id.blank?

      AgentRuns::Cancel.call(agent_run: @agent_run, skip_status_update: true)
      @agent_run.reload
    end

    # @spec RUNNER-PROVISIONING-002
    def create_agent_run(issue: nil, work_item: nil, custom_prompt: nil, source_pull_request_number: nil, agent_type: nil, runner_identifier: nil, goal: nil, trigger_type: "manual", priority_tier: nil, blocked_by_issue_ids: [], plan_docs: [])
      goal ||= params[:goal].presence || "create_pr"
      goal = "create_pr" unless AgentRun::GOALS.include?(goal)

      requested_agent_type = agent_type || params[:agent_type].presence
      requested_runner_identifier = runner_identifier || params[:runner].presence
      resolved_runner = resolve_runner_selection(
        requested_agent_type: requested_agent_type,
        requested_runner_identifier: requested_runner_identifier,
        goal: goal
      )
      raise NoRunnableRunnerError, "No runnable runner could be resolved for this project. Add or enable a runner to start agent runs." unless resolved_runner

      resolved_agent_type = runner_key_to_agent_type(resolved_runner.runner_key)

      host_attributes = resolved_container_host_attributes(runner: resolved_runner)
      external_metadata = host_attributes[:external_metadata] || {}
      if ActiveModel::Type::Boolean.new.cast(params[:selected_runner_only])
        external_metadata = external_metadata.merge("runner_selection_mode" => "selected_only")
      end
      explicit_runner = requested_runner_identifier.present? || requested_agent_type.present? || external_metadata["runner_selection_mode"] == "selected_only"
      external_metadata["requested_runner_id"] = resolved_runner.id if explicit_runner
      external_metadata = external_metadata.merge("plan_docs" => plan_docs) if plan_docs.any?

      ActiveRecord::Base.transaction do
        # Issue-scoped creation shares the recovery lock: a recovery that
        # checks all goals cannot race another controller action creating a
        # differently-goaled run for the same issue.
        issue.lock! if issue

        # @spec LABEL-CONTROL-007 — In ignored mode any manual run against a
        # specific issue or PR marks it as Paid's to work on; auto-pick on
        # the same project will pick it up without waiting for a label.
        Issues::ActivatePaid.call(
          project: @project,
          issue: issue,
          pull_request_number: source_pull_request_number
        )

        agent_run = AgentRun.create!(
          project: @project,
          issue: issue,
          # @spec UNIFIED-WORK-ITEMS-005
          work_item: work_item,
          initiating_user: current_user,
          runner: explicit_runner ? resolved_runner : nil,
          requested_model: @requested_model,
          requested_model_source: @requested_model ? "explicit" : "automatic",
          agent_type: resolved_agent_type,
          custom_prompt: custom_prompt,
          source_pull_request_number: source_pull_request_number,
          goal: goal,
          # @spec REVIEW-DEPTH-006 — snapshot the project's effective
          # review_depth preset at creation time (covers manual UI review
          # runs queued through create_review_runs_and_redirect) so later
          # project changes cannot retroactively alter the run's review
          # behavior.
          review_depth_snapshot: @project.effective_review_depth,
          container_host: host_attributes[:container_host],
          external_metadata: external_metadata,
          trigger_type: trigger_type,
          status: "queued",
          priority_tier: priority_tier,
          blocked_by_issue_ids: blocked_by_issue_ids
        )
        attach_marketplace_entries(agent_run: agent_run)
        apply_continuation_grant(agent_run)
        agent_run
      end
    end

    # RDR-077 §3: goals map to the phase that owns the work they perform.
    # @spec AUTOMATION-PHASES-004
    MANUAL_START_PHASES = {
      "create_feature" => Automation::Phases::DISCOVERY,
      "enhance_issue" => Automation::Phases::ISSUE_PREPARATION,
      "analyze_issue" => Automation::Phases::ISSUE_PREPARATION,
      "create_pr" => Automation::Phases::CODING,
      "review" => Automation::Phases::CODING,
      "create_issue" => Automation::Phases::CODING,
      "lid_planning" => Automation::Phases::CODING
    }.freeze

    # The run form's goal radios. Each goal's continuation plan is embedded so
    # the goal toggle can refresh the section client-side.
    RUN_FORM_GOALS = %w[create_pr create_issue review enhance_issue create_feature].freeze
    MANUAL_CREATE_GOALS = (RUN_FORM_GOALS + [ "lid_planning" ]).freeze

    # @spec MODEL-SELECTION-006
    def manual_model_request
      model_id = params[:requested_model].to_s.strip.presence
      return unless model_id

      result = Models::RequestPolicy.call(project: @project, model_id: model_id, explicit: true)
      raise InvalidManualModelError, result.error unless result.success?

      result.model.model_id
    end

    # Dedicated layered-verification entry points own their feature-flag and
    # authorization checks. Do not let the generic manual-run endpoint bypass
    # those rollout guards.
    # @spec LAYERED-VERIFY-010 @spec LAYERED-VERIFY-012
    def manual_create_goal
      goal = params[:goal].presence
      return "create_pr" unless goal
      return goal if MANUAL_CREATE_GOALS.include?(goal)

      if goal.in?(AgentRun::LAYERED_VERIFICATION_GOALS)
        raise InvalidManualGoalError, "Layered-verification runs must be started from their dedicated entry point."
      end

      raise InvalidManualGoalError, "Unsupported agent run goal: #{goal}"
    end

    # @spec AUTOMATION-PHASES-010
    def manual_start_plan(goal:)
      return unless phase_model_governed?

      phase = MANUAL_START_PHASES[goal.to_s]
      return if phase.nil?

      Automation::ManualStart::Plan.new(
        project: @project,
        user: current_user,
        phase: phase,
        goal: goal,
        endpoint: params[:continuation_endpoint],
        continuation_selected: params[:continuation_authorized].present?
      )
    end

    def default_manual_start_plan(goal)
      phase = MANUAL_START_PHASES[goal.to_s]
      return if phase.nil?

      Automation::ManualStart::Plan.new(project: @project, user: current_user, phase:, goal:)
    end

    # Per-goal continuation plans for the run form's goal toggle, keyed by the
    # form's goal radios. Empty unless the phase model governs the project.
    # @spec AUTOMATION-PHASES-004
    def continuation_plans_by_goal
      return {} unless phase_model_governed?

      RUN_FORM_GOALS.index_with do |goal|
        default_manual_start_plan(goal)&.payload
      end.compact
    end

    # The form always carries the notice it rendered; a policy change between
    # render and submission returns the updated notice for review instead of
    # silently omitting a newly permitted continuation.
    # @spec AUTOMATION-PHASES-011
    def manual_start_policy_changed?(plan)
      plan.policy_changed_since?(params[:continuation_notice_signature])
    end

    def phase_model_governed?
      Automation::RolloutGuard.enabled?(@project)
    end

    def load_continuation_authority
      return unless phase_model_governed?

      phase = Automation::ManualStart::Plan.phase_for_goal(@agent_run.goal)
      return unless phase

      # The shared delegation projection (RDR-080 surface parity): this
      # surface reads authority through the same read model as settings,
      # API, and MCP instead of assembling grants and policy inline.
      # @spec PROJECT-DELEGATION-005
      projection = ProjectDelegation::Projection.for_work_item(project: @project, work_item: @agent_run)
      @continuation_phase = phase
      @continuation_grants = projection.continuation_grants(phase)
      @continuation_authority = projection.phase_decision(phase)
      @delegated_authorizations = if FeatureFlags.enabled?(:project_delegation, project: @project)
        projection.authorizations
      else
        []
      end
    end

    # @spec AUTOMATION-PHASES-005
    def apply_continuation_grant(agent_run)
      plan = @manual_start_plan
      return unless plan&.continuation_selected

      work_item = continuation_work_item(agent_run)
      plan.build_grant(issue: work_item)
    end

    # A grant belongs to the work item and its linked chain: an issue, or the
    # source issue behind the run's pull request.
    def continuation_work_item(agent_run)
      return agent_run.issue if agent_run.issue

      pull_request = @project.issues.pull_requests_only
        .find_by(github_number: agent_run.source_pull_request_number)
      pull_request&.parent_issue || pull_request
    end

    def attach_marketplace_entries(agent_run:)
      manual_entry_ids = params.permit(marketplace_entry_ids: []).fetch(:marketplace_entry_ids, nil)
      account_auto_attach_required = marketplace_auto_attach_required_for_current_account?

      MarketplaceEntries::AttachToRun.call(
        agent_run: agent_run,
        manual_entry_ids: manual_entry_ids,
        auto_attach_enabled: marketplace_auto_attach_enabled_for_current_user?,
        account_auto_attach_required: account_auto_attach_required
      )
    rescue => e
      Rails.logger.warn(
        message: "agent_execution.marketplace_attachment_failed",
        agent_run_id: agent_run.id,
        error_class: e.class.name,
        error: e.message
      )
      raise if account_auto_attach_required || Array(manual_entry_ids).any?
      raise unless e.is_a?(ActiveRecord::RecordNotFound)
    end

    def copy_marketplace_attachments(source_run:, target_run:)
      attachments = source_run.agent_run_marketplace_entries.includes(:marketplace_entry, :marketplace_entry_version).ordered.to_a
      return if attachments.empty?

      attachments.each do |attachment|
        target_run.agent_run_marketplace_entries.create!(
          marketplace_entry: attachment.marketplace_entry,
          marketplace_entry_version: attachment.marketplace_entry_version,
          attachment_source: attachment.attachment_source,
          position: attachment.position,
          selection_reason: attachment.selection_reason,
          rendered_format: attachment.rendered_format,
          rendered_payload: attachment.rendered_payload
        )
      end

      MarketplaceEntries::RerenderForRun.call(agent_run: target_run)
    end

    def marketplace_auto_attach_enabled_for_current_user?
      !!rls_safe_current_user.settings&.marketplace_auto_attach_enabled?
    end

    def marketplace_auto_attach_required_for_current_account?
      !!@project.account.tenant_setting&.marketplace_auto_attach_required?
    end

    def marketplace_entries_for_new_run
      @project.account.marketplace_entries.active.where.not(current_version_id: nil).ordered.includes(:current_version)
    end

    def enqueue_resume_run(pr)
      create_agent_run(
        source_pull_request_number: pr.github_number,
        runner_identifier: settings_owner&.settings&.default_runner_identifier_for_goal("create_pr"),
        goal: "create_pr",
        trigger_type: AgentRun.retry_trigger_type_for(
          project: @project,
          source_pull_request_number: pr.github_number,
          goal: "create_pr"
        )
      )
      ProcessRunQueueJob.perform_later
      :enqueued
    rescue NoRunnableRunnerError => e
      Rails.logger.warn(
        message: "agent_execution.resume_run_skipped",
        reason: e.message,
        pull_request_number: pr.github_number
      )
      :no_provider
    rescue ActiveRecord::RecordNotUnique => e
      constraint_message = e.cause&.message || e.message
      if constraint_message.include?("idx_agent_runs_unique_active_pr")
        Rails.logger.warn(
          message: "agent_execution.resume_run_skipped",
          reason: "run_already_queued",
          pull_request_number: pr.github_number
        )
        :already_active
      else
        raise
      end
    end

    def create_run_and_redirect(on_error_path:, **attrs)
      budget_result = CostBudgets::Check.call(@project)
      unless budget_result[:allowed]
        Rails.logger.info(
          message: "agent_execution.budget_check_blocked",
          project_id: @project.id,
          reason: budget_result[:reason]
        )
        redirect_to on_error_path, alert: "Your project's AI budget has been reached. Please adjust your budget settings or try again later."
        return
      end

      issue = attrs[:issue]
      goal = attrs[:goal]
      priority_tier = attrs[:priority_tier]

      agent_run = nil
      github_sync_args = nil
      ActiveRecord::Base.transaction do
        agent_run = create_agent_run(**attrs)
        github_sync_args = apply_priority_label(issue, priority_tier) if issue && priority_tier
      end

      if github_sync_args
        label_name, stale_labels = github_sync_args
        sync_priority_label_to_github(issue, label_name, stale_labels)
      end

      ProcessRunQueueJob.perform_later

      audit_event("agent_run.created", metadata: { agent_run_id: agent_run.id, project_name: @project.name, goal: goal })

      capacity_user = settings_owner || current_user
      admission = Capacity::RunAdmission.call(user: capacity_user, project: @project, goal: goal,
        agent_run: agent_run, selected_host: agent_run.container_host)
      notice = if admission[:allowed] && AgentRun.queued.count <= 1
        "Agent run created and will start momentarily."
      else
        "Agent run queued. It will start automatically when a slot opens."
      end

      redirect_to project_path(@project), notice: notice
    rescue NoRunnableRunnerError => e
      redirect_to on_error_path, alert: e.message, flash: { runner_setup_required: true }
    rescue InvalidDockerHostSelectionError => e
      redirect_to on_error_path, alert: e.message
    rescue ActiveRecord::RecordInvalid => e
      redirect_to on_error_path, alert: e.message
    rescue ActiveRecord::RecordNotUnique => e
      alert = if (e.cause&.message || e.message).include?("proxy_token")
        "An unexpected error occurred. Please try again."
      else
        "An agent run is already queued or in progress."
      end
      redirect_to on_error_path, alert: alert
    end

    def runner_key_to_agent_type(runner_key)
      Runner.agent_type_for(runner_key)
    end

    def agent_type_to_runner_key(agent_type)
      Runner.runner_key_for_agent_type(agent_type)
    end

    def managed_runner_key?(runner_key)
      Runner.supported_runner_key?(runner_key)
    end

    def retry_runner_options_for(agent_run)
      current_runner = current_retry_runner_for(agent_run)

      enabled_retry_runner_entries.filter_map do |identifier, runner|
        agent_type = runner_key_to_agent_type(runner.runner_key)
        next unless AgentRun::AGENT_TYPES.include?(agent_type)

        {
          runner_key: identifier,
          agent_type: agent_type,
          label: runner.display_name,
          current: current_runner.present? && runner.id == current_runner.id
        }
      end
    end

    def current_retry_runner_for(agent_run)
      return agent_run.runner if agent_run.runner

      runner_key = agent_type_to_runner_key(agent_run.agent_type)
      return unless runner_key

      Runner.for_identifier(settings_owner, runner_key)
    end

    def retry_agent_type_for(agent_run)
      requested_runner_identifier = params[:runner].presence
      requested_agent_type = params[:agent_type].presence

      return agent_run.agent_type if requested_runner_identifier.blank? && requested_agent_type.blank?

      if requested_runner_identifier.present?
        runner = configured_runner_for_retry(requested_runner_identifier)
        return nil unless runner

        requested_agent_type = runner_key_to_agent_type(runner.runner_key)
      end
      return nil unless retry_agent_type_allowed?(requested_agent_type)

      requested_agent_type
    end

    def retry_agent_type_allowed?(agent_type)
      return false unless AgentRun::AGENT_TYPES.include?(agent_type)

      runner_key = agent_type_to_runner_key(agent_type)
      return true unless managed_runner_key?(runner_key)

      enabled_retry_runners.any? { |runner| runner.runner_key == runner_key }
    end

    def log_failed_retry_decision(decision_point:, signals:, error:)
      OrchestrationDecision.record(
        project: @project,
        issue: @agent_run.issue,
        agent_run: @agent_run,
        decision_point: decision_point,
        action: "retry",
        status: "failed",
        signals: signals,
        result: {
          error_class: error.class.name,
          error_message: error.message
        }
      )
    end

    def resolve_runner_selection(requested_agent_type:, requested_runner_identifier:, goal:)
      owner = settings_owner
      return unless owner

      configured_identifiers = UserSetting.enabled_agent_runners(owner, identifiers: true)
      priority_identifiers = owner.settings.runner_priority_for_goal(goal, identifiers: true)
      default_identifier = priority_identifiers.first

      if requested_runner_identifier.present?
        runner = configured_runner_for_retry(requested_runner_identifier)
        return runner if runner
      end

      if requested_agent_type.present? && AgentRun::AGENT_TYPES.include?(requested_agent_type)
        requested_runner_key = agent_type_to_runner_key(requested_agent_type)
        matches = enabled_retry_runners.select { |entry| entry.runner_key == requested_runner_key }
        runner = matches.find(&:subscription?) || matches.first
        return runner if runner
      end

      selected_identifier = if configured_identifiers.include?(default_identifier)
        default_identifier
      else
        priority_identifiers.first || configured_identifiers.first
      end

      runner_for_identifier(selected_identifier)
    end

    def runner_for_identifier(identifier)
      Runner.for_identifier(settings_owner, identifier)
    end

    # Returns [identifier, runner] pairs for all enabled agent runners,
    # bulk-loaded in two queries to avoid N+1.
    def enabled_retry_runner_entries
      @enabled_retry_runner_entries ||= begin
        owner = settings_owner
        unless owner
          []
        else
          identifiers = UserSetting.enabled_agent_runners(owner, identifiers: true)

          routing_ids = []
          plain_keys = []
          identifiers.each do |id|
            if Runner.routing_key?(id)
              routing_ids << Runner.id_from_routing_key(id)
            else
              plain_keys << id
            end
          end

          runners_by_id = owner.runners.kept_only.where(id: routing_ids).index_by(&:id)
          runners_by_key = owner.runners.kept_only.where(runner_key: plain_keys).ordered
            .group_by(&:runner_key)

          identifiers.filter_map do |identifier|
            runner = if Runner.routing_key?(identifier)
              runners_by_id[Runner.id_from_routing_key(identifier)]
            else
              group = runners_by_key[identifier]
              next unless group
              # Prefer subscription entry, matching Runner.for_identifier behavior
              group.find(&:subscription?) || group.first
            end
            next unless runner

            [ identifier, runner ]
          end
        end
      end
    end

    def settings_owner
      @settings_owner ||= @project.effective_owner
    end

    def enabled_retry_runners
      @enabled_retry_runners ||= enabled_retry_runner_entries.map(&:last)
    end

    def configured_runner_for_retry(identifier)
      return if identifier.blank?

      identifier = identifier.to_s
      if Runner.routing_key?(identifier)
        enabled_retry_runners.find { |entry| entry.routing_key == identifier }
      else
        # Prefer subscription entry when multiple runners share the same key,
        # matching Runner.for_identifier backward-compat behavior.
        matches = enabled_retry_runners.select { |entry| entry.runner_key == identifier }
        matches.find(&:subscription?) || matches.first
      end
    end

    def termination_guardrail_type(agent_run)
      agent_run.guardrail_violation_type.presence ||
        agent_run.guardrail_context&.dig("violation_type").presence ||
        "unknown"
    end

    def safe_return_target
      normalized_return_to(params[:return_to])
    end

    def create_review_runs_and_redirect(pr_ids:, on_error_path:, custom_prompt:, goal:)
      # Soft gate: budget is re-checked at execution time in ProcessRunQueueJob#start_claimed_run,
      # so over-queuing is caught before any spend occurs.
      budget_result = CostBudgets::Check.call(@project)
      unless budget_result[:allowed]
        redirect_to on_error_path, alert: "Your project's AI budget has been reached. Please adjust your budget settings or try again later."
        return
      end

      prs = @project.issues.pull_requests_only.where(id: pr_ids)
      if prs.empty?
        redirect_to on_error_path, alert: "None of the selected pull requests could be found."
        return
      end

      # Filter out PRs that already have active (unfinished) runs server-side,
      # since the client-side disabled checkbox can be bypassed or hit by a race.
      active_pr_numbers = @project.agent_runs
        .where(source_pull_request_number: prs.map(&:github_number), status: AgentRun::UNFINISHED_STATUSES)
        .pluck(:source_pull_request_number)
      prs = prs.where.not(github_number: active_pr_numbers) if active_pr_numbers.any?
      if prs.empty?
        redirect_to on_error_path, alert: "All selected pull requests already have active runs."
        return
      end

      ActiveRecord::Base.transaction do
        prs.each do |pr|
          create_agent_run(
            custom_prompt: custom_prompt,
            source_pull_request_number: pr.github_number,
            goal: goal
          )
        end
      end
      ProcessRunQueueJob.perform_later

      notice = if prs.size == 1
        "Agent run queued for PR review."
      else
        "#{prs.size} agent runs queued for PR review."
      end
      redirect_to project_path(@project), notice: notice
    rescue NoRunnableRunnerError => e
      redirect_to on_error_path, alert: e.message, flash: { runner_setup_required: true }
    rescue InvalidDockerHostSelectionError => e
      redirect_to on_error_path, alert: e.message
    rescue ActiveRecord::RecordNotUnique
      # Only proxy_token has a unique index; duplicate PR runs are caught
      # server-side above (active_pr_numbers filter) rather than by a DB constraint.
      redirect_to on_error_path, alert: "An unexpected error occurred. Please try again."
    end

    def create_enhance_issue_runs_and_redirect(issue_ids:, on_error_path:, custom_prompt:, goal:, priority_tier:, success_path: project_path(@project), run_label: "issue enhancement", exclusive_issue_recovery: false)
      budget_result = CostBudgets::Check.call(@project)
      unless budget_result[:allowed]
        redirect_to on_error_path, alert: "Your project's AI budget has been reached. Please adjust your budget settings or try again later."
        return
      end

      issues = @project.issues.issues_only.where(id: issue_ids)
      if issues.empty?
        redirect_to on_error_path, alert: "None of the selected issues could be found."
        return
      end

      github_sync_args_list = []
      active_run_alert = nil
      ActiveRecord::Base.transaction do
        issues = issues.order(:id).lock.to_a
        active_runs = @project.agent_runs.where(issue_id: issues.map(&:id), status: AgentRun::UNFINISHED_STATUSES)
        active_runs = active_runs.where(goal: goal) unless exclusive_issue_recovery
        active_issue_ids = active_runs.pluck(:issue_id).to_set
        issues.reject! { |issue| active_issue_ids.include?(issue.id) }

        if issues.empty?
          active_run_alert = exclusive_issue_recovery ?
            "An existing queued or running run must be reconciled before resuming this hold." :
            "All selected issues already have an active #{run_label} run."
          raise ActiveRecord::Rollback
        end

        issues.each do |issue|
          create_agent_run(
            issue: issue,
            custom_prompt: custom_prompt,
            goal: goal,
            priority_tier: priority_tier
          )
          resume_issue_from_manual_review(issue)
          sync_args = apply_priority_label(issue, priority_tier) if priority_tier
          github_sync_args_list << [ issue, sync_args ] if sync_args
        end
      end

      if active_run_alert
        redirect_to on_error_path, alert: active_run_alert
        return
      end

      github_sync_args_list.each do |issue, (label_name, stale_labels)|
        sync_priority_label_to_github(issue, label_name, stale_labels)
      end

      ProcessRunQueueJob.perform_later

      notice = if issues.size == 1
        "Agent run queued for #{run_label}."
      else
        "#{issues.size} agent runs queued for #{run_label}."
      end
      redirect_to success_path, notice: notice
    rescue NoRunnableRunnerError => e
      redirect_to on_error_path, alert: e.message, flash: { runner_setup_required: true }
    rescue InvalidDockerHostSelectionError => e
      redirect_to on_error_path, alert: e.message
    rescue ActiveRecord::RecordNotUnique
      redirect_to on_error_path, alert: "An unexpected error occurred. Please try again."
    end

    def create_feature_run_and_redirect(feature_description:, on_error_path:, priority_tier: nil)
      budget_result = CostBudgets::Check.call(@project)
      unless budget_result[:allowed]
        redirect_to on_error_path, alert: "Your project's AI budget has been reached. Please adjust your budget settings or try again later."
        return
      end

      # Extract a short title from the first line of the description.
      title = feature_description.lines.first&.strip&.truncate(120) || "New Feature"
      body = feature_description

      # Create a GitHub issue to hold the feature brief and clarifying questions.
      client = @project.client
      unless client
        redirect_to on_error_path, alert: "GitHub access is not configured for this project."
        return
      end

      gh_issue = client.create_issue(
        @project.full_name,
        title: "[Feature] #{title}",
        body: body
      )
      issue = Issues::UpsertFromGithub.call(project: @project, github_issue: gh_issue)

      # Build an initial feature brief from the description.
      feature_brief = {
        "title" => title,
        "problem" => feature_description
      }

      agent_run = nil
      github_sync_args = nil
      ActiveRecord::Base.transaction do
        agent_run = create_agent_run(
          issue: issue,
          custom_prompt: nil,
          goal: "create_feature",
          priority_tier: priority_tier
        )
        # Store the feature brief in external_metadata.
        agent_run.update!(external_metadata: agent_run.external_metadata.merge("feature_brief" => feature_brief))
        # @spec FEATURE-APPROVAL-014 — wire the run to a FeatureIntent so the
        # Inbox decision flow (#3864) has a real record to show during design
        # review. The brief issue is linked to the feature in the same
        # transaction so a failure rolls back both writes.
        FeatureIntents::AttachFromAgentRun.call(
          agent_run: agent_run,
          goal: "create_feature",
          brief: feature_brief
        )
        github_sync_args = apply_priority_label(issue, priority_tier) if priority_tier
      end

      if github_sync_args
        label_name, stale_labels = github_sync_args
        sync_priority_label_to_github(issue, label_name, stale_labels)
      end

      ProcessRunQueueJob.perform_later

      audit_event("agent_run.created", metadata: { agent_run_id: agent_run.id, project_name: @project.name, goal: "create_feature" })

      notice = "Feature creation run queued. The agent will analyze your description and may ask clarifying questions if more detail is needed."
      redirect_to project_path(@project), notice: notice
    rescue NoRunnableRunnerError => e
      redirect_to on_error_path, alert: e.message, flash: { runner_setup_required: true }
    rescue InvalidDockerHostSelectionError => e
      redirect_to on_error_path, alert: e.message
    rescue ActiveRecord::RecordInvalid => e
      redirect_to on_error_path, alert: e.message
    rescue ActiveRecord::RecordNotUnique
      redirect_to on_error_path, alert: "An unexpected error occurred. Please try again."
    end

    def compute_pr_priority_tiers(pull_requests)
      priority_labels = @project.effective_priority_labels
      pull_requests.each_with_object({}) do |pr, hash|
        tier = Project::PRIORITY_TIERS.find do |t|
          label_name = priority_labels[t]
          label_name && pr.labels.include?(label_name)
        end
        hash[pr.id] = tier
      end
    end

    def available_run_runner_options
      enabled_retry_runner_entries.map do |identifier, runner|
        [ runner.display_name, identifier ]
      end
    end

    def available_docker_host_options(include_inherit: false, runner: nil, eligible_hosts: nil)
      options = []
      options << [ "Inherit saved placement preference", "" ] if include_inherit

      active_runs_by_host = AgentRun.joins(:project)
        .where(projects: { account_id: @project.account_id }, status: AgentRun::UNFINISHED_STATUSES)
        .group(:container_host)
        .count

      eligible_hosts ||= docker_host_selection_context(runner: runner)[:eligible_hosts]

      options + eligible_hosts.map do |host|
        active_runs = active_runs_by_host.fetch(host.identifier, 0)
        [ "#{host.display_name} (#{host.backend_type}, #{host.available_slots(active_run_count: active_runs)} slots free)", host.identifier ]
      end
    end

    def runner_for_docker_host_param
      identifier = params[:runner].to_s.presence
      return if identifier.blank?

      runner_for_identifier(identifier)
    end

    def current_eligible_host_identifier(runner: nil, eligible_hosts: nil)
      preferred_identifier = @project.effective_preferred_docker_host_identifier
      return nil if preferred_identifier.blank?

      eligible_hosts ||= docker_host_selection_context(runner: runner)[:eligible_hosts]
      eligible_hosts.find { |host| host.identifier == preferred_identifier }&.identifier
    end

    def resolved_container_host_attributes(runner: nil)
      Containers::ResolveHostForRun.for_queue(
        project: @project,
        runner: runner,
        account: current_account,
        requested_container_host: params[:container_host].to_s.presence
      )
    end

    def retry_container_host_attributes(runner:)
      requested_host = if params.key?(:container_host)
        params[:container_host].to_s.presence
      else
        @agent_run.container_host_selection["explicit_host"].presence
      end
      attributes = Containers::ResolveHostForRun.for_queue(
        project: @project, runner: runner, account: current_account, requested_container_host: requested_host)
      selection = @agent_run.fresh_queue_selection_attributes[:external_metadata]
      attributes[:external_metadata].merge!(selection.slice("zdr_required", "requested_runner_id"))
      attributes[:external_metadata]["requested_runner_id"] = runner.id if params[:runner].present? && runner
      selected_only = if params.key?(:selected_runner_only)
        ActiveModel::Type::Boolean.new.cast(params[:selected_runner_only])
      else
        selection["runner_selection_mode"] == "selected_only"
      end
      if selected_only
        attributes[:external_metadata] = attributes.fetch(:external_metadata, {}).merge("runner_selection_mode" => "selected_only")
      end
      attributes
    end

    def docker_host_selection_context(runner: nil)
      @docker_host_selection_contexts ||= {}
      cache_key = runner&.id || runner&.runner_key || :none
      @docker_host_selection_contexts[cache_key] ||= begin
        auth_source = runner&.subscription? ? subscription_auth_source_for(runner) : nil
        {
          auth_source: auth_source,
          eligible_hosts: eligible_docker_hosts_for_manual_selection(runner: runner, auth_source: auth_source)
        }
      end
    end

    def eligible_docker_hosts_for_manual_selection(runner: nil, auth_source: nil)
      docker_host_scope_for_manual_selection(runner: runner, auth_source: auth_source).ordered.select do |host|
        docker_host_eligible_for_manual_selection?(host, auth_source: auth_source)
      end
    end

    def docker_host_eligible_for_manual_selection?(host, auth_source: nil)
      return true if auth_source.nil?

      subscription_auth_eligibility_for(host, auth_source: auth_source).eligible?
    end

    def subscription_auth_eligibility_for(host, auth_source:)
      Runners::SubscriptionAuthEligibility.call(
        backend: docker_host_backend_capabilities(host),
        auth_source: auth_source,
        proxy_reachable: host.required_network_status == "ready"
      )
    end

    def docker_host_backend_capabilities(host)
      Struct.new(:identifier, :supports_host_paths?).new(host.identifier, host.local?)
    end

    def docker_host_scope_for_manual_selection(runner:, auth_source:)
      return current_account.docker_hosts.placement_ready_for_agent_runs if unrestricted_network_required?(runner:, auth_source:)

      current_account.docker_hosts.placement_ready_for_restricted_agent_runs
    end

    def unrestricted_network_required?(runner:, auth_source:)
      runner&.requires_direct_outbound? ||
        auth_source&.managed?
    end

    def subscription_auth_source_for(runner)
      Runners::SubscriptionAuthEligibility.resolve_source(account: current_account, runner_key: runner.runner_key)
    end

    def default_runner_for_goal(goal)
      identifier = settings_owner&.settings&.default_runner_identifier_for_goal(goal)
      return if identifier.blank?

      Runner.for_identifier(settings_owner, identifier)
    end
  end
end
