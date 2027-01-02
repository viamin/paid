# frozen_string_literal: true

class ProjectsController < ApplicationController
  include AuditLogging

  before_action :set_project, only: [ :show, :edit, :update, :destroy, :toggle_auto_pick, :toggle_auto_merge, :toggle_pause, :update_issue_control_state, :refresh_code_scanning_availability, :enable_dependabot_alerts, :quality_resume, :detect_services, :detect_screenshot_settings, :commit_screenshot_config, :ensure_labels, :cleanup_paid_labels, :cleanup_stale_runs, :start_preview, :stop_preview, :restart_preview, :start_lid, :start_setup_chat, :finish_setup ]
  before_action :load_dependabot_ingestion_notification, only: [ :edit, :update ]
  skip_after_action :verify_authorized, only: :index

  NULLS_LAST_SORT_ATTRIBUTES = %w[last_agent_run_at last_github_activity_at].freeze
  AUTO_PICK_PARTIALS = {
    "index" => "projects/auto_pick_toggle_index"
  }.freeze
  AUTO_MERGE_PARTIALS = {
    "index" => "projects/auto_merge_toggle_index"
  }.freeze

  def index
    base_scope = policy_scope(Project).includes(:github_token, :github_installation)
    @q = base_scope.ransack(params[:q])
    @q.sorts = "last_agent_run_at desc" if @q.sorts.empty?
    @projects = apply_nulls_last_ordering(@q.result)
  end

  # @spec DEPENDABOT-COVERAGE-001
  # @spec PROJECT-DASHBOARD-METRICS-001
  # @spec LAYERED-VERIFY-014
  def show
    authorize @project
    @layered_verification_audit_available = Tools::RequestLayeredVerificationAudit.available_for_project?(
      user: current_user,
      project: @project
    )
    @layered_verification_obligations = @project.layered_verification_obligations.order(:external_identity).load if @layered_verification_audit_available
    @dashboard_metrics = ProjectDashboardMetrics::Snapshot.fetch(project: @project)
    @open_dependabot_alert_coverages = @project.dependabot_alert_coverages
      .where(alert_state: "open")
      .order(last_detected_at: :desc)
      .limit(50)
      .load
    @preview_session = PreviewSession.for_project(@project).active.recent.first ||
      PreviewSession.for_project(@project).where(status: PreviewSession::TERMINAL_STATUSES).recent.first
    tracker_configuration = IssueTrackers::ResolveConfiguration.call(project: @project, user: current_user)
    @external_links = @project.header_external_links(tracker_configuration: tracker_configuration)
    @recent_agent_runs = @project.agent_runs.excluding_synthetic.recent.includes(:runner, :issue, project: [ :created_by, :account ]).limit(10).to_a
    AgentRun.preload_final_runner_records(@recent_agent_runs)
    @stale_agent_runs_count = @project.agent_runs.stale_for_cleanup.count
    @show_stale_cleanup_action = policy(@project).update? && @stale_agent_runs_count.positive?
    AgentRun.preload_source_pull_requests(@recent_agent_runs)
    AgentRun.preload_created_issue_records(@recent_agent_runs)
    settings = current_user.settings
    open_items = @project.issues.where(github_state: "open").order(github_number: :desc)
    @issues = open_items.issues_only.includes(:sub_issues, feature_intent_issues: :feature_intent).limit(settings.max_issues_per_page)
    @issue_lifecycle_statuses = Issue.lifecycle_statuses(@issues)
    @paid_prs_by_issue_id = Issue.open_paid_generated_prs_by_issue_id(
      project: @project, issue_ids: @issues.map(&:id)
    )
    @pull_requests = open_items.pull_requests_only.limit(settings.max_prs_per_page)
    visible_issue_ids = @issues.map(&:id) + @pull_requests.map(&:id)
    @merge_notification_issue_ids = current_user.issue_merge_subscriptions.on_merge
      .where(issue_id: visible_issue_ids)
      .pluck(:issue_id)
    @paused_agent_runs = @project.agent_runs.paused
      .includes(:issue, :runner, project: [ :created_by, :account ])
      .order(paused_at: :desc, created_at: :desc)
      .to_a
    AgentRun.preload_final_runner_records(@paused_agent_runs)
    @paused_runs_by_issue_id = @paused_agent_runs.each_with_object({}) do |run, h|
      h[run.issue_id] ||= run if run.issue_id.present?
    end
    @paused_runs_by_pr_number = @paused_agent_runs.each_with_object({}) do |run, h|
      h[run.source_pull_request_number] ||= run if run.source_pull_request_number.present?
    end
    @pr_numbers_with_queued_auto_continue = @project.pr_numbers_with_queued_auto_continue
    @pr_numbers_with_active_runs = @project.pr_numbers_with_active_runs
    @cost_budgets = @project.cost_budgets.load
    @quality_summary = QualityMetrics::DashboardStats.overview(project: @project)
    if @project.auto_merge_enabled?
      @recent_merged_pull_requests = @project.issues
        .pull_requests_only
        .where(github_state: "closed", pr_review_phase: "merged")
        .includes(:parent_issue)
        .order(github_updated_at: :desc, updated_at: :desc)
        .limit(10)

      closing_issue_numbers = @recent_merged_pull_requests.flat_map(&:closing_referenced_issue_numbers).uniq
      @merged_pull_request_closed_issues_by_number =
        if closing_issue_numbers.any?
          @project.issues
            .issues_only
            .where(github_number: closing_issue_numbers)
            .index_by(&:github_number)
        else
          {}
        end
    else
      @recent_merged_pull_requests = Issue.none
      @merged_pull_request_closed_issues_by_number = {}
    end
    @collector_runs = CollectorRun
      .joins(:project_version)
      .where(project_versions: { project_id: @project.id })
      .includes(:project_version)
      .order(created_at: :desc)
      .limit(20)
    @latest_failed_collector_runs =
      if @project.knowledge_status == "failed"
        failed_collector_runs_for_latest_version
      else
        CollectorRun.none
      end
    @artifact_counts = Rails.cache.fetch(
      KnowledgeArtifact.artifact_counts_cache_key(@project.id),
      expires_in: 10.minutes
    ) do
      KnowledgeArtifact.active
        .for_project(@project)
        .group(:artifact_type)
        .count
        .sort_by { |_, count| -count }
    end
    @okf_export_available = Rails.cache.fetch(
      KnowledgeArtifact.okf_export_available_cache_key(@project.id),
      expires_in: 10.minutes
    ) do
      KnowledgeArtifact.active
        .for_project(@project)
        .where(artifact_type: Knowledge::Okf::Export::EXPORTABLE_ARTIFACT_TYPES)
        .with_active_chunks
        .exists?
    end
  end

  def new
    @project = current_account.projects.build
    @github_tokens = policy_scope(GithubToken).active
    @github_installations = policy_scope(GithubInstallation).active
    # @spec ONBOARD-CHAT-018
    @project.github_installation = @github_installations.first if @github_tokens.empty? && @github_installations.one?
    authorize @project
  end

  def create
    @github_tokens = policy_scope(GithubToken).active
    @github_installations = policy_scope(GithubInstallation).active

    # @spec PROJECT-CREATION-002
    return create_blank_project if params[:creation_mode] == "create"

    @project = current_account.projects.build(project_params)
    # Creation never grants label-write authority, even if a client submits a
    # mode parameter. Read & write is a confirmed transition on saved settings.
    # @spec LABEL-INTEGRATION-001
    @project.label_integration_mode = "read_only"
    assign_selected_github_credential(@project)
    @project.created_by = current_user
    @project.allowed_github_usernames = [ @project.owner ] if @project.allowed_github_usernames.blank?
    authorize @project

    unless @project.github_installation&.active? || @project.github_token&.active?
      @project.errors.add(:base, "must select either a GitHub token or GitHub App installation that is active")
      return render :new, status: :unprocessable_content
    end

    # @spec ONBOARD-CHAT-018
    # A cached repository selection cannot prove the installation still has access.
    if @project.github_token && @project.github_id.present? && @project.default_branch.present?
      save_project_with_cached_data
    else
      fetch_github_metadata
    end
  end

  def edit
    authorize @project
    @github_tokens = policy_scope(GithubToken).where(revoked_at: nil)
    @github_installations = policy_scope(GithubInstallation).active
    @github_auth_source = selected_github_auth_source
    @paid_agents_installation = @project.paid_agents_installation(installations: @github_installations)
    @available_service_containers = policy_scope(ServiceContainer).configured_services.where.not(id: @project.service_container_ids).order(:name)
    @available_mcp_server_definitions = policy_scope(McpServerDefinition).where.not(id: @project.mcp_server_definition_ids).order(:name)
    @project_mcp_servers = @project.project_mcp_servers.includes(:mcp_server_definition).to_a
    @upstream_prefill = load_upstream_prefill
    load_screenshot_settings_context
  end

  # Runs for edit and update so a failed settings save that re-renders the
  # edit page keeps the Dependabot ingestion warning and its recovery action
  # visible instead of silently dropping both.
  # @spec DEPENDABOT-COVERAGE-002
  def load_dependabot_ingestion_notification
    @dependabot_ingestion_notification = Notification.active.find_by(
      account: @project.account, source: "dependabot_alert_coverage_ingestion", subject: @project
    )
  end
  private :load_dependabot_ingestion_notification

  # @spec PR-ESCALATION-030 PR-ESCALATION-031 PARTIAL-CLOSEOUT-CONFIG-002
  def update
    authorize @project
    @github_tokens = policy_scope(GithubToken).where(revoked_at: nil)
    @github_installations = policy_scope(GithubInstallation).active

    update_params = project_params
    requested_label_mode = update_params[:label_integration_mode]
    if requested_label_mode.present? && requested_label_mode != @project.label_integration_mode &&
        params[:label_mode_transition_confirmed] != "true"
      return redirect_to edit_project_path(@project, label_mode_transition: requested_label_mode),
        alert: "Review the label integration transition and confirm it before saving."
    end
    if update_params.key?(:lid_mode)
      submitted_mode = update_params[:lid_mode].presence
      update_params[:lid_mode] = submitted_mode
      # Lock the override only when the mode actually changes. The select
      # is always submitted on save, so treating an unchanged value as an
      # override would permanently pin a nil/auto-detected project to off
      # and block future sync/import detection from enabling LID. An
      # existing override is preserved as-is; Re-detect clears it.
      update_params[:lid_mode_overridden] = true if @project.lid_mode != submitted_mode
    end
    @github_auth_source = selected_github_auth_source(update_params)
    @paid_agents_installation = @project.paid_agents_installation(installations: @github_installations)
    update_params = update_params.merge(allowed_github_usernames: parse_usernames_csv) if params.dig(:project, :allowed_github_usernames_csv)
    update_params = update_params.merge(auto_pick_skip_labels: parse_auto_pick_skip_labels) if auto_pick_skip_labels_param_submitted?
    update_params = update_params.merge(security_alert_types: parse_security_alert_types) if security_alert_types_param_submitted?
    update_params = update_params.merge(review_settings: build_review_settings) if params.dig(:project, :review_settings)
    update_params = update_params.merge(screenshot_settings: build_screenshot_settings) if params.dig(:project, :screenshot_settings)
    if screenshot_action_requested?
      return handle_screenshot_action(update_params[:screenshot_settings] || @project.effective_screenshot_settings)
    end

    assign_selected_github_credential(@project, update_params)
    update_params = update_params.except(:github_auth_source, :github_token_id, :github_installation_id)

    previous_label_mode = @project.label_integration_mode
    Project.transaction do
      @project.update!(update_params)
      import_label_control_state_if_needed(previous_label_mode)
      redetect_lid_mode! if redetect_lid_mode_requested?
    end
    label_provisioning_result = provision_labels_after_opt_in(previous_label_mode)
    refresh_code_scanning_after_enable if enabling_security_scan?(update_params)

    metadata = { name: @project.name, changed_fields: @project.saved_changes.except("updated_at").keys }
    if update_params.key?(:pr_escalation_limits_suspended_until)
      metadata[:pr_escalation_limits_suspended_until] = @project.pr_escalation_limits_suspended_until&.utc&.iso8601(6)
    end
    audit_event("project.updated", metadata: metadata)
    if label_provisioning_result&.any_errors?
      return redirect_to edit_project_path(@project, anchor: "labels"),
        alert: "Project settings were saved, but GitHub labels were not fully synced: #{label_provisioning_result.notice_message}. Retry with Sync Labels to GitHub."
    end

    redirect_to @project, notice: "Project was successfully updated."
  rescue GithubClient::Error, Faraday::Error => e
    redirect_to edit_project_path(@project, anchor: "labels"),
      alert: "Project settings were saved, but GitHub labels could not be synced: #{e.message}. Retry with Sync Labels to GitHub."
  rescue ActiveRecord::RecordInvalid
    ensure_github_app_installation_error
    @available_service_containers = policy_scope(ServiceContainer).configured_services.where.not(id: @project.service_container_ids).order(:name)
    @available_mcp_server_definitions = policy_scope(McpServerDefinition).where.not(id: @project.mcp_server_definition_ids).order(:name)
    @project_mcp_servers = @project.project_mcp_servers.includes(:mcp_server_definition).to_a
    @upstream_prefill = load_upstream_prefill
    load_screenshot_settings_context
    render :edit, status: :unprocessable_content
  end

  # Preview is the default so this destructive operation always has a review
  # step. Passing `execute=true` is the separate confirmation.
  def cleanup_paid_labels # @spec LABEL-INTEGRATION-006
    authorize @project, :update?
    return cleanup_paid_labels_preview unless params[:execute] == "true"

    result = Projects::CleanupPaidLabels.execute(project: @project)
    redirect_to edit_project_path(@project, anchor: "labels"), notice: "Removed #{result.removed.size} Paid label(s)."
  rescue ArgumentError => e
    redirect_to edit_project_path(@project, anchor: "labels"), alert: e.message
  rescue GithubClient::Error => e
    redirect_to edit_project_path(@project, anchor: "labels"), alert: "Could not clean up Paid labels: #{e.message}"
  end

  def cleanup_paid_labels_preview
    @cleanup_paid_labels_preview = Projects::CleanupPaidLabels.preview(project: @project)
    render :cleanup_paid_labels_preview
  end
  private :cleanup_paid_labels_preview

  def import_label_control_state_if_needed(previous_label_mode) # @spec LABEL-INTEGRATION-005
    return unless @project.label_integration_mode == "ignored"
    return if previous_label_mode == "ignored"

    Projects::ImportLabelControlState.call(project: @project)
  end
  private :import_label_control_state_if_needed

  # @spec LABEL-INTEGRATION-009
  def provision_labels_after_opt_in(previous_label_mode)
    return unless previous_label_mode != "read_write" && @project.label_integration_mode == "read_write"

    Projects::EnsureStandardLabels.call(project: @project)
  end
  private :provision_labels_after_opt_in

  # @spec GITHUB-SYNC-020
  def refresh_code_scanning_availability
    authorize @project, :update?
    result = SecurityAlerts::CodeScanningAvailability.call(project: @project, enable: true)
    notice = result.available? ? "Code-scanning availability refreshed and enabled." : "GitHub code scanning is unavailable for this repository."
    redirect_to edit_project_path(@project), notice:
  rescue => e
    redirect_to edit_project_path(@project), alert: "Could not refresh code-scanning availability: #{e.message}"
  end

  # @spec DEPENDABOT-COVERAGE-002
  def enable_dependabot_alerts
    authorize @project, :update?
    result = SecurityAlerts::EnableDependabotAlerts.call(project: @project)
    audit_event("project.dependabot_alerts_enabled", subject: @project, metadata: {
      repository: @project.full_name, result: result.status
    })
    notice = result.status == :already_enabled ? "Dependabot alerts were already enabled; alert discovery was verified." : "Dependabot alerts and the dependency graph are enabled; alert discovery was verified. Automatic security update pull requests remain a separate GitHub choice."
    redirect_to edit_project_path(@project), notice: notice
  rescue GithubClient::Error, Faraday::Error => e
    audit_event("project.dependabot_alerts_enablement_failed", subject: @project, metadata: {
      repository: @project.full_name, error_class: e.class.name
    })
    redirect_to edit_project_path(@project), alert: "GitHub could not enable or verify Dependabot alerts: #{e.message}. Check Administration: write and Dependabot alerts read access at #{@project.github_security_settings_url}."
  end

  def toggle_auto_pick
    toggle_automation(:auto_pick, AUTO_PICK_PARTIALS)
  end

  def toggle_auto_merge
    authorize @project, :update?
    # Upstream mode (#4078): auto-merge is never available for PRs opened in
    # the upstream repository, so the toggle cannot cycle it on.
    # @spec UPSTREAM-GATE-004
    if @project.upstream_pr_target?
      return redirect_to @project, alert: "Auto-merge is not available while PRs target the upstream repository."
    end

    next_mode = case @project.auto_merge_mode
    when "off" then "dependabot_only"
    when "dependabot_only" then "all"
    else "off"
    end
    @project.update!(auto_merge_mode: next_mode)

    respond_to do |format|
      format.turbo_stream do
        render turbo_stream: turbo_stream.replace(
          ActionView::RecordIdentifier.dom_id(@project, :auto_merge_toggle),
          partial: "projects/auto_merge_toggle_index",
          locals: { project: @project }
        )
      end
      format.html { redirect_to @project }
    end
  end

  def toggle_pause
    authorize @project, :update?
    if @project.paused?
      @project.unpause!
    else
      @project.pause!
    end

    respond_to do |format|
      format.turbo_stream do
        render turbo_stream: turbo_stream.replace(
          ActionView::RecordIdentifier.dom_id(@project, :pause_toggle),
          partial: "projects/pause_toggle",
          locals: { project: @project }
        )
      end
      format.html { redirect_to @project }
    end
  end

  # @spec LABEL-CONTROL-002
  def update_issue_control_state
    authorize @project, :update?

    Issues::UpdateControlState.call(
      issue: @project.issues.find(params.require(:issue_id)), actor: current_user,
      action: params.require(:control_action), priority: params[:priority], reason: params[:reason]
    )
    redirect_to @project, notice: "Local control state updated."
  rescue ArgumentError, ActiveRecord::RecordInvalid => e
    redirect_to @project, alert: e.message
  end

  def start_lid
    # @spec LID-RUNS-002
    authorize @project, :run_agent?

    if @project.lid_mode.present?
      redirect_to @project, alert: "LID is already configured (mode: #{@project.lid_mode}). Use Re-detect to refresh."
      return
    end

    if lid_planning_run_in_flight?
      redirect_to @project, alert: "A LID planning run is already queued or in progress for this project."
      return
    end

    budget_result = CostBudgets::Check.call(@project)
    unless budget_result[:allowed]
      redirect_to @project, alert: "Your project's AI budget has been reached. Please adjust your budget settings or try again later."
      return
    end

    runner = resolve_lid_planning_runner
    unless runner
      redirect_to @project, alert: "No runnable agent runner is available. Please configure a runner first."
      return
    end

    host_attrs = Containers::ResolveHostForRun.for_queue(
      project: @project,
      runner: runner,
      account: current_account
    )

    agent_run = AgentRun.create!(
      project: @project,
      initiating_user: current_user,
      runner: nil,
      agent_type: Runner.agent_type_for(runner.runner_key),
      goal: "lid_planning",
      plan_doc_source: lid_planning_params[:plan_doc_source],
      trigger_type: "manual",
      status: "queued",
      **host_attrs
    )

    ProcessRunQueueJob.perform_later

    audit_event("agent_run.created", metadata: { agent_run_id: agent_run.id, project_name: @project.name, goal: "lid_planning" })

    redirect_to @project, notice: "LID planning run queued. Paid will analyze the repository and open a docs-only Planning PR for your review."
  rescue ActiveRecord::RecordInvalid => e
    redirect_to @project, alert: e.message
  rescue ActiveRecord::RecordNotUnique
    redirect_to @project, alert: "A LID planning run is already queued or in progress for this project."
  end

  # Starts the recommended chat setup channel for a blank project: creates a
  # project-scoped chat session whose system prompt is the grill-me bootstrap
  # questionnaire, and marks the project's setup as in progress.
  # @spec PROJECT-CREATION-009
  def start_setup_chat
    authorize ChatSession.new(account: current_account, project: @project), :create?

    unless @project.setup_pending?
      redirect_to @project, notice: "Project setup is already completed."
      return
    end

    chat_session = ChatSessions::Create.call(
      account: current_account,
      user: current_user,
      project_id: @project.id,
      title: "Set up #{@project.name}"
    )
    @project.setup_started!

    audit_event("project.setup_chat_started", metadata: { project_name: @project.name, chat_session_id: chat_session.id })

    redirect_to chat_session_path(chat_session),
      notice: "Chat setup started. Answer the questionnaire to capture your project's initial choices."
  rescue ArgumentError => e
    redirect_to @project, alert: "Could not start chat setup: #{e.message}"
  end

  # Marks a blank project's setup as completed (manual dismiss/skip path).
  # @spec PROJECT-CREATION-011
  def finish_setup
    authorize @project, :update?

    if @project.setup_pending?
      @project.setup_completed!
      audit_event("project.setup_finished", metadata: { project_name: @project.name })
    end

    redirect_to @project, notice: "Project setup marked as completed."
  end

  def quality_resume
    authorize @project, :update?

    resumed = @project.quality_resume!(
      metadata: {
        resumed_by_user_id: current_user.id,
        resumed_by_user_email: current_user.email
      }
    )

    respond_to do |format|
      format.html do
        if resumed
          redirect_to edit_project_path(@project), notice: "Quality pause was resumed."
        else
          redirect_to edit_project_path(@project), notice: "Project is not quality-paused."
        end
      end
      format.json { render json: { resumed: resumed, quality_paused: @project.reload.quality_paused? } }
    end
  end

  def detect_services
    authorize @project, :update?

    result = Projects::DetectServices.call(project: @project)

    if result.any_detected?
      added = result.apply(@project)
      redirect_to edit_project_path(@project), notice: result.notice_message(added)
    else
      redirect_to edit_project_path(@project), notice: "No service dependencies detected in repository files."
    end
  rescue GithubClient::Error => e
    redirect_to edit_project_path(@project), alert: "Could not detect services: #{e.message}"
  end

  def detect_screenshot_settings
    authorize @project, :update?

    perform_screenshot_detection(screenshot_settings_for_action)
  rescue GithubClient::Error => e
    redirect_to edit_project_path(@project, anchor: "screenshots"),
      alert: "Could not detect screenshot settings: #{e.message}"
  end

  def commit_screenshot_config
    authorize @project, :update?

    perform_screenshot_commit(screenshot_settings_for_action)
  rescue GithubClient::Error, Octokit::Error => e
    redirect_to edit_project_path(@project, anchor: "screenshots"),
      alert: "Could not commit screenshot config: #{e.message}"
  end

  def ensure_labels
    authorize @project, :update?
    unless @project.upstream_feature_enabled?(:upstream_issue_labeling)
      return redirect_to edit_project_path(@project), alert: "Syncing labels to the upstream repository is unavailable in upstream mode."
    end

    result = Projects::EnsureStandardLabels.call(project: @project)

    if result.any_errors?
      redirect_to edit_project_path(@project), alert: result.notice_message
    else
      redirect_to edit_project_path(@project), notice: result.notice_message
    end
  rescue GithubClient::ApiError => e
    redirect_to edit_project_path(@project), alert: "Could not sync labels: #{e.message}"
  rescue GithubClient::AuthenticationError => e
    redirect_to edit_project_path(@project), alert: "GitHub authentication failed: #{e.message}"
  end

  def cleanup_stale_runs
    authorize @project, :update?

    cleaned_count = AgentRuns::CleanupStale.call(project: @project)
    message = cleaned_count.positive? ? "Cleaned up #{cleaned_count} stale agent run(s)." : "No stale agent runs needed cleanup."
    redirect_to project_path(@project), notice: message
  end

  # @spec LIVE-PREVIEW-003
  # Starts a preview and queues it for real provisioning. The session is left
  # in the +provisioning+ lifecycle state so the UI reflects the asynchronous
  # provisioning lifecycle rather than declaring readiness before a live app,
  # tunnel, or container exists. The provisioning worker transitions it to
  # +ready+ (or +failed+) once the app is actually serving.
  def start_preview
    # @spec LIVE-PREVIEW-003
    authorize @project, :update?

    branch_name = preview_branch_name_param.presence || @project.default_branch
    queue_preview_provision!(branch_name:)

    redirect_to project_path(@project, anchor: "preview"),
      notice: "Preview queued for #{branch_name}. It will become available once provisioning completes."
  end

  def stop_preview
    authorize @project, :update?

    sessions = PreviewSession.for_project(@project).non_terminal.to_a
    sessions.each { |session| stop_preview_session(session) }
    notice = sessions.empty? ? "No preview was running." : "Preview stopped."

    redirect_to project_path(@project, anchor: "preview"), notice: notice
  rescue Previews::Lifecycle::Error => e
    redirect_to project_path(@project, anchor: "preview"), alert: "Preview stop failed: #{e.message}"
  end

  def restart_preview
    # @spec LIVE-PREVIEW-003
    authorize @project, :update?

    last_branch = PreviewSession.for_project(@project).recent.first&.branch_name
    branch_name = preview_branch_name_param.presence || last_branch.presence || @project.default_branch
    queue_preview_provision!(branch_name:)

    redirect_to project_path(@project, anchor: "preview"),
      notice: "Preview restarted for #{branch_name}. It will become available once provisioning completes."
  end

  def destroy
    authorize @project

    if params[:name_confirmation] != @project.name
      redirect_to edit_project_path(@project), alert: "Project name does not match. Please type the exact project name to confirm deletion."
      return
    end

    name = @project.name
    @project.destroy!
    audit_event("project.deleted", metadata: { name: name })
    redirect_to projects_path, notice: "Project was successfully deleted."
  end

  private

  def resolve_audit_subject
    @project
  end

  def toggle_automation(feature, partials)
    authorize @project, :update?
    attribute = :"#{feature}_enabled"
    @project.update!(attribute => !@project.public_send(:"#{attribute}?"))

    respond_to do |format|
      format.turbo_stream do
        partial = partials.fetch(params[:context], partials.fetch("index"))
        render turbo_stream: turbo_stream.replace(
          ActionView::RecordIdentifier.dom_id(@project, :"#{feature}_toggle"),
          partial: partial,
          locals: { project: @project }
        )
      end
      format.html { redirect_to @project }
    end
  end

  def preview_branch_name_param
    params[:branch_name].to_s.strip.presence
  end

  # @spec LIVE-PREVIEW-003
  # Stops any in-flight previews for the project and creates a new session in
  # the +pending+ (queued) lifecycle state, then enqueues provisioning. The
  # session stays +pending+ until the worker actually picks it up and begins
  # real work, so the UI can show a distinct "queued" state under worker
  # backlog instead of advertising provisioning before anything has started.
  # It is never marked ready until a live app, tunnel, and container exist.
  def queue_preview_provision!(branch_name:)
    session = nil
    sessions_to_teardown = []

    PreviewSession.transaction do
      @project.with_lock do
        # Select in-flight sessions and mark them stopped under the same lock so
        # that the sessions we stop are exactly the sessions we tear down.
        # Capturing the set before the lock left a race: the provision job or
        # another request could make a session non-terminal in the gap between
        # the snapshot and the mark_stopped! sweep, stopping its row without
        # ever calling Previews::Teardown — leaking its container, tunnel, and
        # port reservation until a later orphan sweep.
        PreviewSession.for_project(@project).non_terminal.each do |existing|
          existing.mark_stopped!
          sessions_to_teardown << existing
        end
        session = PreviewSession.build_for(
          project: @project,
          branch_name: branch_name,
          created_by: current_user
        )
        session.save!
      end
    end

    # Teardown runs AFTER the transaction committed so external side effects
    # (container stop/delete, tunnel port release) are never orphaned by a
    # rollback: if the transaction fails, the sessions still look active and
    # still have their live resources intact; if it succeeds, the rows are
    # already stopped before we tear anything down.
    sessions_to_teardown.each { |s| Previews::Teardown.call(s) }
    PreviewSessions::ProvisionJob.perform_later(session.id)
  end

  # Tears down a preview session's live infrastructure (tunnel port + container)
  # before transitioning it to stopped, so stopping a preview releases the
  # resources it actually provisioned rather than only updating the row.
  #
  # Callers wrapped in a DB transaction MUST NOT use this method inline;
  # instead split the two steps across the transaction boundary (see
  # +queue_preview_provision!+ above for the pattern).
  def stop_preview_session(session)
    Previews::Teardown.call(session)
    session.mark_stopped!
  end
  def apply_nulls_last_ordering(scope)
    sort = @q.sorts.first
    return scope unless sort && NULLS_LAST_SORT_ATTRIBUTES.include?(sort.name)

    column = Project.arel_table[sort.name]
    direction = sort.dir == "desc" ? column.desc : column.asc
    scope.reorder(direction.nulls_last, Project.arel_table[:created_at].desc)
  end

  def failed_collector_runs_for_latest_version
    latest_version_id = @project.project_versions.by_recency.pick(:id)
    return CollectorRun.none unless latest_version_id

    CollectorRun.failed.where(project_version_id: latest_version_id)
  end

  def assign_selected_github_credential(project, params_hash = project_params)
    github_auth_source = params_hash[:github_auth_source].presence
    github_token_id = params_hash[:github_token_id].presence
    github_installation_id = params_hash[:github_installation_id].presence

    if github_auth_source == "app"
      project.github_installation = project.paid_agents_installation(installations: @github_installations)
      project.github_token = nil
      return if project.github_installation.present?

      project.errors.add(:github_installation, "must be installed for #{project.full_name}")
    elsif github_auth_source == "pat"
      project.github_installation = nil
      project.github_token = current_account.github_tokens.find_by(id: github_token_id)
      project.errors.add(:github_token, "must belong to the same account") if github_token_id.present? && project.github_token.blank?
    elsif github_installation_id
      project.github_installation = current_account.github_installations.find_by(id: github_installation_id)
      project.errors.add(:github_installation, "must belong to the same account") if project.github_installation.blank?
      project.github_token = nil
    elsif github_token_id
      project.github_token = current_account.github_tokens.find_by(id: github_token_id)
      project.errors.add(:github_token, "must belong to the same account") if project.github_token.blank?
      project.github_installation = nil
    end
  end

  def set_project
    @project = policy_scope(Project).includes(:github_token, :github_installation, :created_by).find(params[:id])
  end

  def project_params
    params.require(:project).permit(:github_auth_source, :github_token_id, :github_installation_id,
      :git_push_pat_fallback_enabled, :git_push_fallback_token_id, :owner, :repo, :name, :active,
      :poll_interval_seconds, :max_execution_seconds, :github_id, :default_branch,
      :token_budget_max_input_tokens,
      :owner_reviewer_login, :merge_method, :max_draft_review_rounds, :auto_pick_enabled, :auto_merge_mode,
      :quiet_mode,
      :max_pr_auto_continue_tokens,
      :pr_escalation_limits_suspended_until,
      :intent_threshold, :technical_threshold,
      :pr_approval_escalation_hours,
      :allow_bot_authored_pr_auto_merge, :auto_fix_merge_conflicts, :auto_scan_security,
      :lid_mode, :tdd_mode,
      :new_feature_delivery_policy, :confidence_delivery_enrollment_enabled,
      :question_exploration_enabled,
      :generated_label_name, :automation_label_name,
      :label_integration_mode,
        :enhance_issue_needs_input_label_name, :enhance_issue_enhanced_label_name,
      :max_enhance_issue_reevaluation_rounds,
      :auto_add_labels_enabled, :automation_on_label_enabled,
      :inherit_priority_labels,
      :auto_enhance_enabled,
      :knowledge_evolution_enabled,
      :retry_failed_manual_runs,
      :auto_release_granularity,
      :plan_review_timeout_hours,
      :max_issue_runner_failures,
      :acceptance_audit_max_attempts,
      :source_closure_automatic_max_attempts,
      :source_closure_operator_max_attempts,
      :agent_run_lifecycle_sync_enabled,
      :pr_target, :upstream_full_name,
      auto_pick_skip_labels: [],
      allowed_github_usernames: [],
      security_alert_types: [],
      priority_labels: Project::PRIORITY_TIERS)
  end

  def redetect_lid_mode_requested?
    ActiveModel::Type::Boolean.new.cast(params.dig(:project, :redetect_lid_mode))
  end

  def redetect_lid_mode!
    Projects::DetectLidMode.from_project_repository(project: @project, force: true)
    @project.reload
  end

  def lid_planning_params
    source = params[:plan_doc_source].to_s.strip
    { plan_doc_source: source.presence }
  end

  # Rejects double-submit / page refresh: a queued, running, paused, or parked
  # (rate_limited) lid_planning run will each try to open their own docs-only
  # Planning PR, so block until it reaches a terminal status.
  def lid_planning_run_in_flight?
    @project.agent_runs.exists?(
      goal: "lid_planning",
      status: AgentRun::DEDUP_BLOCKING_STATUSES
    )
  end

  # Resolves the runner for a lid_planning run using the same owner-scoped
  # priority chain as Projects::AgentRunsController#resolve_runner_selection:
  # project owner's settings (not the initiating user's), enabled-runner
  # filtering, and runner_priority_for_goal ordering.
  def resolve_lid_planning_runner
    owner = @project.effective_owner
    return unless owner

    configured_identifiers = UserSetting.enabled_agent_runners(owner, identifiers: true)
    priority_identifiers = owner.settings.runner_priority_for_goal("lid_planning", identifiers: true)
    default_identifier = priority_identifiers.first

    selected_identifier = if configured_identifiers.include?(default_identifier)
      default_identifier
    else
      priority_identifiers.find { |id| configured_identifiers.include?(id) } || configured_identifiers.first
    end

    Runner.for_identifier(owner, selected_identifier)
  end

  def selected_github_auth_source(params_hash = nil)
    source = params_hash&.[](:github_auth_source).presence || params.dig(:project, :github_auth_source).presence || @project.github_auth_source
    Project::GITHUB_AUTH_SOURCES.include?(source) ? source : @project.github_auth_source
  end

  def ensure_github_app_installation_error
    return unless @github_auth_source == "app"
    return if @paid_agents_installation.present?

    @project.errors.add(:github_installation, "must be installed for #{@project.full_name}")
  end

  TERMINATION_KEYS = %i[max_review_rounds max_review_goal_retries stop_when_no_comments quality_threshold timeout_minutes].freeze

  # @spec REVIEW-DEPTH-003
  def build_review_settings
    termination_permit = { termination: TERMINATION_KEYS }
    rs = params.require(:project).permit(
      review_settings: [
        :enabled, :wait_for_reviews, :address_all_bot_reviews,
        { ci_stages: { ready_checks: [], deferred_checks: [] } },
        { main_ci_recovery: [ :enabled, :executor_revision, :required_workflows_text ] },
        { methods: {
          copilot: [ :enabled, termination_permit ],
          paid_agent: [ :enabled, :review_depth, termination_permit ],
          ci_action: [ :enabled, :action_name, termination_permit ],
          manual: [ :enabled, :reviewer_login, termination_permit ],
          codex: [ :enabled, termination_permit ]
        } }
      ]
    ).dig(:review_settings)

    return {} unless rs

    # @spec STAGED-CI-006
    settings = rs.to_h
    if !settings.key?("ci_stages") && @project.review_settings.is_a?(Hash) && @project.review_settings.key?("ci_stages")
      settings["ci_stages"] = @project.review_settings["ci_stages"]
    end
    if !settings.key?("main_ci_recovery") && @project.review_settings.is_a?(Hash) && @project.review_settings.key?("main_ci_recovery")
      settings["main_ci_recovery"] = @project.review_settings["main_ci_recovery"]
    end
    cast_review_settings(settings)
  end

  def cast_review_settings(settings)
    settings["enabled"] = ActiveModel::Type::Boolean.new.cast(settings["enabled"]) if settings.key?("enabled")
    settings["wait_for_reviews"] = ActiveModel::Type::Boolean.new.cast(settings["wait_for_reviews"]) if settings.key?("wait_for_reviews")
    settings["address_all_bot_reviews"] = ActiveModel::Type::Boolean.new.cast(settings["address_all_bot_reviews"]) if settings.key?("address_all_bot_reviews")
    normalize_main_ci_recovery_settings(settings)

    if settings["methods"].is_a?(Hash)
      settings["methods"].each_value do |config|
        next unless config.is_a?(Hash)

        config["enabled"] = ActiveModel::Type::Boolean.new.cast(config["enabled"]) if config.key?("enabled")
        config["action_name"] = config["action_name"].presence if config.key?("action_name")
        config["reviewer_login"] = config["reviewer_login"].presence if config.key?("reviewer_login")
        # @spec REVIEW-DEPTH-003 — coerce blank review_depth submissions by
        # removing the key entirely so the default ("balanced") can take over
        # without persisting a literal nil. Values outside the known
        # vocabulary pass through unchanged so the model's validation can
        # reject them with a clear error rather than silently coercing.
        if config.key?("review_depth")
          depth = config["review_depth"]
          normalized = depth.is_a?(String) ? depth.strip.presence : depth
          if normalized.nil?
            config.delete("review_depth")
          else
            config["review_depth"] = normalized
          end
        end
        next unless config["termination"].is_a?(Hash)

        term = config["termination"]
        term["max_review_rounds"] = term["max_review_rounds"].present? ? term["max_review_rounds"].to_i : nil
        term["max_review_goal_retries"] = term["max_review_goal_retries"].present? ? term["max_review_goal_retries"].to_i : nil
        term["timeout_minutes"] = term["timeout_minutes"].present? ? term["timeout_minutes"].to_i : nil
        term["stop_when_no_comments"] = ActiveModel::Type::Boolean.new.cast(term["stop_when_no_comments"]) if term.key?("stop_when_no_comments")
        term["quality_threshold"] = term["quality_threshold"].presence
      end
    end

    settings
  end

  # @spec MAIN-CI-007
  def normalize_main_ci_recovery_settings(settings)
    recovery = settings["main_ci_recovery"]
    return unless recovery.is_a?(Hash)

    recovery["enabled"] = ActiveModel::Type::Boolean.new.cast(recovery["enabled"]) if recovery.key?("enabled")
    recovery["executor_revision"] = recovery["executor_revision"].to_s.strip.presence if recovery.key?("executor_revision")
    workflow_paths = recovery.delete("required_workflows_text")
    recovery["required_workflows"] = workflow_paths.to_s.lines.map(&:strip).reject(&:blank?) unless workflow_paths.nil?
  end

  def build_screenshot_settings
    raw = params.require(:project).permit(
      screenshot_settings: [ :enabled, :driver, :config_path, :auto_capture, :verification_enabled, :setup_commands_text, { service_dependencies: [] } ]
    ).fetch(:screenshot_settings, {})

    existing = @project.effective_screenshot_settings
    existing.merge(
      "enabled" => ActiveModel::Type::Boolean.new.cast(raw[:enabled]),
      "driver" => raw[:driver].presence || existing["driver"],
      "config_path" => raw[:config_path].presence || Project::DEFAULT_SCREENSHOT_SETTINGS["config_path"],
      "auto_capture" => ActiveModel::Type::Boolean.new.cast(raw[:auto_capture]),
      "verification_enabled" => ActiveModel::Type::Boolean.new.cast(raw[:verification_enabled]),
      "service_dependencies" => Array(raw[:service_dependencies]).map(&:to_s).map(&:strip).reject(&:blank?).uniq,
      "setup_commands" => raw[:setup_commands_text].to_s.lines.map(&:strip).reject(&:blank?).uniq
    )
  end

  def screenshot_settings_for_action
    return @project.effective_screenshot_settings unless params.dig(:project, :screenshot_settings)

    build_screenshot_settings
  end

  def screenshot_action_requested?
    params[:screenshot_action].present?
  end

  def handle_screenshot_action(settings)
    case params[:screenshot_action]
    when "detect"
      perform_screenshot_detection(settings)
    when "commit"
      perform_screenshot_commit(settings)
    else
      redirect_to edit_project_path(@project, anchor: "screenshots"),
        alert: "Unknown screenshot action."
    end
  rescue GithubClient::Error, Octokit::Error => e
    message = params[:screenshot_action] == "commit" ? "Could not commit screenshot config" : "Could not detect screenshot settings"
    redirect_to edit_project_path(@project, anchor: "screenshots"),
      alert: "#{message}: #{e.message}"
  end

  def perform_screenshot_detection(settings)
    detection = Projects::Screenshots::DetectFramework.call(project: @project)
    settings = settings.merge(
      "driver" => detection.driver,
      "service_dependencies" => detection.service_dependencies,
      "setup_commands" => detection.setup_commands,
      "detection" => {
        "framework" => detection.framework,
        "confidence" => detection.confidence,
        "suggested_config" => detection.suggested_config,
        "suggested_yaml" => detection.suggested_yaml,
        "detected_at" => detection.detected_at
      }
    )
    @project.update!(screenshot_settings: settings)

    redirect_to edit_project_path(@project, anchor: "screenshots"),
      notice: "Detected #{detection.framework} with #{detection.confidence} confidence."
  end

  def perform_screenshot_commit(settings)
    repo_config = Projects::Screenshots::RepoConfig.call(
      project: @project,
      path: settings["config_path"]
    ).config
    generated_yaml = YAML.dump(@project.screenshot_preview_config(
      repo_config: repo_config,
      settings: settings
    ))

    result = Projects::Screenshots::CommitConfig.call(
      project: @project,
      config_path: settings["config_path"],
      content: generated_yaml
    )

    @project.update!(
      screenshot_settings: settings.deep_merge(
        "detection" => settings.fetch("detection", {}).merge(
          "suggested_yaml" => generated_yaml,
          "commit_pull_request_url" => result.pull_request_url
        )
      )
    )

    redirect_to edit_project_path(@project, anchor: "screenshots"),
      notice: "Created screenshot config PR: #{result.pull_request_url}"
  end

  def parse_usernames_csv
    params.dig(:project, :allowed_github_usernames_csv).to_s.split(",").map(&:strip).reject(&:blank?).uniq
  end

  def auto_pick_skip_labels_param_submitted?
    raw = params[:project]
    raw&.key?(:auto_pick_skip_labels) ||
      raw&.key?(:auto_pick_skip_labels_csv) ||
      raw&.key?(:auto_pick_skip_labels_override)
  end

  def parse_auto_pick_skip_labels
    raw = params.require(:project)
    return AutoPickSkipLabels.normalize(raw[:auto_pick_skip_labels]) if raw.key?(:auto_pick_skip_labels)
    return nil unless ActiveModel::Type::Boolean.new.cast(raw[:auto_pick_skip_labels_override])

    AutoPickSkipLabels.parse_csv(raw[:auto_pick_skip_labels_csv])
  end

  # The form always submits a `project[security_alert_types][]` checkbox list
  # (a hidden "" entry sits ahead of the visible boxes so unchecking every
  # checkbox still posts the array key). The only way the param is missing is
  # a partial submit (CSRF failure, Turbolinks race, etc.) — in that case we
  # leave the existing selection alone rather than collapsing to `[]` and
  # silently disabling every scan.
  def security_alert_types_param_submitted?
    params.dig(:project, :security_alert_types).is_a?(Array)
  end

  def parse_security_alert_types
    allowed = Project::SECURITY_ALERT_TYPE_OPTIONS.map(&:first)
    Array(params.dig(:project, :security_alert_types)).map(&:to_s).uniq & allowed
  end

  def load_screenshot_settings_context
    @screenshot_settings = @project.effective_screenshot_settings
    @screenshot_status = @project.effective_screenshot_status
    @screenshot_service_options = policy_scope(ServiceContainer).configured_services.order(:name)
    @screenshot_repo_config_result ||= load_screenshot_repo_config_result
    @screenshot_preview_config = @project.screenshot_preview_config(
      repo_config: @screenshot_repo_config_result.config
    )
    @screenshot_conflicts = @project.screenshot_config_conflicts(
      repo_config: @screenshot_repo_config_result.config
    )
  end

  def load_screenshot_repo_config_result
    Projects::Screenshots::RepoConfig.call(
      project: @project,
      path: @project.effective_screenshot_settings["config_path"]
    )
  rescue StandardError => e
    Rails.logger.warn(
      message: "projects.screenshots.repo_config_load_failed",
      project_id: @project.id,
      error: e.message
    )
    Projects::Screenshots::RepoConfig::Result.new(
      config: {},
      content: nil,
      error: "Could not load repository screenshot config: #{e.message}"
    )
  end

  # Resolves the fork-parent prefill for the upstream PR target field. Always
  # returns a Projects::ForkParentPrefill::Prefill result so the form has a
  # stable contract — failures are logged but never bubble up to the user.
  # @spec PR-TARGET-009
  def load_upstream_prefill
    Projects::ForkParentPrefill.call(@project)
  rescue StandardError => e
    Rails.logger.info(
      message: "projects.upstream_prefill.failed",
      component: "project_settings",
      project_id: @project.id,
      error_class: e.class.name,
      error: e.message
    )
    Projects::ForkParentPrefill::Prefill.unavailable("controller_failure")
  end

  def save_project_with_cached_data
    @project.name = @project.name.presence || @project.repo

    if @project.save
      check_code_scanning_availability(@project)
      TenantConfigurations::ApplyProjectDefaults.call(@project)
      audit_event("project.created", metadata: { name: @project.name, github_url: "https://github.com/#{@project.full_name}" })
      redirect_to @project, notice: "Project was successfully added."
    else
      render :new, status: :unprocessable_content
    end
  end

  # Creates a blank GitHub repository and the matching Paid project.
  # @spec PROJECT-CREATION-002
  # @spec PROJECT-CREATION-006
  def create_blank_project
    @project = current_account.projects.build
    authorize @project, :create?

    result = Projects::CreateBlank.call(
      account: current_account,
      user: current_user,
      github_token: selected_blank_github_token,
      github_installation: selected_blank_github_installation,
      repo_name: params.dig(:project, :repo).to_s,
      owner: params.dig(:project, :owner).presence,
      name: params.dig(:project, :name).presence,
      description: params.dig(:project, :description).presence,
      private: params.dig(:project, :visibility) != "public"
    )

    project = result.project
    audit_event(
      "project.created",
      metadata: { name: project.name, github_url: project.github_url, creation_origin: "blank" }
    )

    redirect_to project_path(project, anchor: "setup"),
      notice: "Project created with a blank repository at #{project.full_name}. " \
              "Chat setup is recommended to capture your initial tooling choices."
  rescue ActiveRecord::RecordInvalid => e
    blank_creation_form_error(e.message, record: e.record)
  rescue Projects::CreateBlank::ValidationError, Github::AppInstallation::Error, GithubClient::Error => e
    blank_creation_form_error(e.message)
  end

  def blank_creation_form_error(message, record: nil)
    @project = record || current_account.projects.build(
      owner: params.dig(:project, :owner).presence,
      repo: params.dig(:project, :repo).to_s,
      name: params.dig(:project, :name).presence
    )
    @project.errors.add(:base, message)
    render :new, status: :unprocessable_content
  end

  def selected_blank_github_token
    id = params.dig(:project, :github_token_id).presence
    current_account.github_tokens.active.find_by(id: id) if id
  end

  def selected_blank_github_installation
    id = params.dig(:project, :github_installation_id).presence
    @github_installations.find_by(id: id) if id
  end

  def fetch_github_metadata
    client = @project.client
    repo_data = client.repository("#{@project.owner}/#{@project.repo}")

    @project.github_id = repo_data.id
    @project.name = @project.name.presence || repo_data.name
    @project.default_branch = repo_data.default_branch
    @project.primary_language = repo_data.language

    if @project.save
      check_code_scanning_availability(@project)
      TenantConfigurations::ApplyProjectDefaults.call(@project)
      audit_event("project.created", metadata: { name: @project.name, github_url: "https://github.com/#{@project.full_name}" })
      redirect_to @project, notice: "Project was successfully added."
    else
      render :new, status: :unprocessable_content
    end
  rescue GithubClient::NotFoundError
    @project.errors.add(:base, "Repository not found. Please check the owner and repository name.")
    render :new, status: :unprocessable_content
  rescue GithubClient::AuthenticationError => e
    @project.errors.add(:base, "GitHub authentication failed: #{e.message}")
    render :new, status: :unprocessable_content
  rescue GithubClient::RateLimitError
    @project.errors.add(:base, "GitHub API rate limit exceeded. Please try again later.")
    render :new, status: :unprocessable_content
  rescue GithubClient::ApiError => e
    @project.errors.add(:base, "GitHub API error: #{e.message}")
    render :new, status: :unprocessable_content
  rescue GithubClient::Error => e
    @project.errors.add(:base, "Unexpected GitHub error: #{e.message}")
    render :new, status: :unprocessable_content
  rescue Github::AppInstallation::Error
    @project.errors.add(:base, "Check that the GitHub App has access to this repository and try again.")
    render :new, status: :unprocessable_content
  rescue Github::AppJwt::Error => e
    @project.errors.add(:base, "GitHub App authentication failed: #{e.message}")
    render :new, status: :unprocessable_content
  end

  def refresh_code_scanning_after_enable
    SecurityAlerts::CodeScanningAvailability.call(project: @project, enable: true)
  rescue => e
    flash[:alert] = "Security scanning was enabled, but GitHub availability could not be refreshed: #{e.message}"
  end

  def enabling_security_scan?(update_params)
    ActiveModel::Type::Boolean.new.cast(update_params[:auto_scan_security]) &&
      !@project.security_alert_types.include?("code_scanning")
  end

  def check_code_scanning_availability(project)
    SecurityAlerts::CodeScanningAvailability.call(project:, enable: false)
  rescue => e
    Rails.logger.warn(
      message: "github_sync.code_scanning_availability_check_failed",
      project_id: project.id,
      error_class: e.class.name
    )
  end
end
