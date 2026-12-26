# frozen_string_literal: true

class AgentRunsController < ApplicationController
  include AgentRunFilterOptions

  # policy_scope handles authorization; verify_policy_scoped is enforced by ApplicationController
  skip_after_action :verify_authorized, only: :index

  def index
    # @spec AGENT-RUNS-INDEX-001 AGENT-RUNS-INDEX-004 AGENT-RUNS-INDEX-005
    # @spec DASHBOARD-LIVE-STATS-004
    runs = policy_scope(AgentRun).excluding_list_payload
      .includes(:runner, project: [ :created_by, :account ], issue: :project)
    base_scope = runs.excluding_synthetic
    show_checks = params.dig(:q, :status_eq) == "queued" || Array(params.dig(:q, :status_in)).include?("queued")
    list_scope = show_checks ? runs.including_queued_checks : base_scope
    @q = list_scope.ransack(params[:q])
    queue_fairness_mode = current_account.tenant_setting!.resolved_queue_fairness_mode

    if params[:sort] == "queue" && queue_sort_compatible?
      @q.sorts.clear if @q.sorts.any?
      @agent_runs = apply_ransack_filters(@q).queue_order_display(mode: queue_fairness_mode)
    else
      @q.sorts = "created_at desc" if @q.sorts.empty?
      @agent_runs = @q.result
    end

    @pagy, @agent_runs = pagy(@agent_runs)
    AgentRun.preload_final_runner_records(@agent_runs)
    AgentRun.preload_source_pull_requests(@agent_runs)
    AgentRun.preload_created_issue_records(@agent_runs)
    cache_key = AgentRun.runner_options_cache_key_for(account_id: current_account.id)
    @runner_options = base_scope.distinct_effective_runner_options(account_id: current_account.id, cache_key: cache_key)
    filter_options_cache_key = AgentRun.filter_options_cache_key_for(account_id: current_account.id, show_checks: show_checks)
    @filter_options = available_filter_options(list_scope, cache_key: filter_options_cache_key)
  end

  def pause_scheduler
    authorize current_account, :update?
    current_account.update!(scheduler_paused_at: Time.current) unless current_account.scheduler_paused?
    redirect_to agent_runs_path, notice: "Scheduler paused. Queued runs will not start until resumed."
  end

  def resume_scheduler
    authorize current_account, :update?
    if current_account.scheduler_paused?
      paused_since = current_account.scheduler_paused_at
      current_account.update!(scheduler_paused_at: nil)
      AgentRuns::RearmManualIssueRecovery.call(projects: current_account.projects, paused_since:)
      ProcessRunQueueJob.perform_later
    end
    redirect_to agent_runs_path, notice: "Scheduler resumed."
  end

  private

  def apply_ransack_filters(search)
    search.result
  end

  def queue_sort_compatible?
    # @spec AGENT-RUNS-INDEX-005
    status_filter = Array(params.dig(:q, :status_in)).reject(&:blank?)
    # Queue sort is only meaningful when already filtered to an unfinished
    # status — otherwise queue_order_display's .unfinished scope silently
    # hides completed/failed runs from the default (unfiltered) view.
    return false if status_filter.empty?

    status_filter.all? { |status| AgentRun::UNFINISHED_STATUSES.include?(status) }
  end
end
