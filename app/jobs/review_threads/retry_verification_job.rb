# frozen_string_literal: true

module ReviewThreads
  # @spec FOCUSED-RUN-020 FOCUSED-RUN-021
  # The scanner supplies the clock. Persist the claim before external work so
  # duplicate deliveries and worker restarts cannot reset the allowance.
  class RetryVerificationJob < ApplicationJob
    include GoodJob::ActiveJobExtensions::Concurrency
    include Automation::PullRequestScanPolicy

    DELAYS = [ 1.minute, 5.minutes, 15.minutes ].freeze
    PENDING_GRACE = 15.minutes
    RETRY_KEY = "review_verification_retry"
    self.perform_timeout = 3.minutes
    good_job_control_concurrency_with(total_limit: 1, key: -> { "review_verification_#{arguments.first}" })

    def self.retry_plan(run)
      state = run.external_metadata[FollowupAssessment::KEY]
      return unless state.is_a?(Hash) && state["status"].in?(%w[unavailable pending])
      return unless state["head_sha"].present? && state["thread_versions"].is_a?(Hash) && state["thread_versions"].present?

      retry_state = run.external_metadata[RETRY_KEY] || {}
      return unless retry_state.is_a?(Hash)
      return if retry_state["oom_runner"].present? && state["status"] == "pending"
      attempts = retry_state.fetch("attempts", 0)
      return unless attempts.is_a?(Integer) && attempts.between?(0, DELAYS.length - 1)
      delay = retry_delay(state, attempts)
      return unless delay

      times = [ state["recorded_at"], retry_state["attempted_at"] ].compact.map { |value| Time.iso8601(value) }
      return if times.empty?
      return if state["recorded_at"].present? && retry_state["attempted_at"].present? &&
        Time.iso8601(retry_state["attempted_at"]) > Time.iso8601(state["recorded_at"])

      if state["reason"] == "provider_unsuccessful"
        runner = FollowupAssessment.oom_retry_runner(run, state, retry_state)
        return unless runner
      end
      { due_at: times.max + delay, runner: runner }
    rescue ArgumentError, TypeError
      nil
    end

    def self.retry_at(run)
      retry_plan(run)&.fetch(:due_at)
    end

    def self.due?(run)
      due = retry_at(run)
      due.present? && due <= Time.current
    end

    # @spec FOCUSED-RUN-021
    def self.reconcile!(run)
      message = recovery_message(run)
      AgentRuns::AdmissionInbox.publish(run, "Review verification needs attention", message) if message
    end

    def self.recovery_message(run)
      state = run.external_metadata.fetch(FollowupAssessment::KEY)
      retry_state = run.external_metadata[RETRY_KEY]
      oom_due = if retry_state.is_a?(Hash) && retry_state["oom_runner"] && state["status"] != "authorized"
        retry_at(run)
      end
      if retry_state.is_a?(Hash) && retry_state["oom_runner"] && state["status"] != "authorized" && oom_due.nil?
        return oom_recovery_message(state, retry_state)
      end
      if state["status"] == "authorized"
        if state["resolution"].blank? && Time.iso8601(state.fetch("recorded_at")) + PENDING_GRACE > Time.current
          return
        end
        "Review verification authorized a resolution, but the threads are still open. Inspect the result before retrying."
      elsif (due = oom_due || retry_at(run))
        perform_later(run.id) if due <= Time.current
        nil
      else
        "Inspect the captured review feedback and verification result. Use Retry on the run page to start a new follow-up."
      end
    rescue ArgumentError, KeyError, TypeError
      "The verification timestamp is missing or invalid. Inspect the run before retrying."
    end
    private_class_method :recovery_message

    def self.oom_recovery_message(state, retry_state)
      current_claim_requests = retry_state["oom_claim_requests"] || retry_state["oom_requests"]
      if state["status"] == "pending" || state["requests"] == current_claim_requests
        return if Time.iso8601(retry_state.fetch("attempted_at")) + PENDING_GRACE > Time.current

        return "The alternate verification did not finish. Inspect the run and use Retry to start a new follow-up."
      end

      "Review verification ran out of memory and the alternate attempt failed. Inspect the run and use Retry to start a new follow-up."
    end
    private_class_method :oom_recovery_message

    def self.retry_delay(state, attempts)
      if state["status"] == "pending"
        return PENDING_GRACE if state["reason"].in?(%w[awaiting_assessment model_request assessment_retry])
        return
      end

      case state["reason"]
      when "provider_unsuccessful", "github_unavailable" then DELAYS[attempts]
      when "verification_timeout" then DELAYS[attempts] unless state.dig("requests", -1, "retryable") == false
      when "diff_budget_exceeded" then DELAYS[attempts] if attempts.zero?
      end
    end
    private_class_method :retry_delay

    def perform(agent_run_id)
      run = AgentRun.find_by(id: agent_run_id)
      return unless run
      plan = self.class.retry_plan(run)
      return unless plan && plan.fetch(:due_at) <= Time.current
      return if pending_owner_active?(run)

      state = claim(run, plan)
      return unless state

      result = Activities::AssessFollowupReviewThreadsActivity.new.execute(
        agent_run_id: run.id, thread_ids: state.fetch("thread_versions").keys, verification_retry: true,
        verification_runner: plan[:runner]
      ) do |candidate|
        candidate.external_metadata[FollowupAssessment::KEY] == state && current?(candidate)
      end
      return unless result[:authorized] && current?(run.reload)

      Activities::ResolveReviewThreadsActivity.new.execute(
        agent_run_id: run.id, thread_ids: result.fetch(:thread_ids), expected_head_sha: result.fetch(:head_sha),
        thread_versions: result.fetch(:thread_versions), rationales: result.fetch(:rationales)
      )
    end

    private

    def tenant_account
      AgentRun.find_by(id: arguments.first)&.project&.account
    end

    # Check the owner outside the database transaction so the Temporal RPC
    # never waits on the run row lock. Claim likewise checks authorization
    # before taking the lock and rechecks only the observed scope and the
    # allowance under it.
    def pending_owner_active?(run)
      return false unless run.external_metadata.dig(FollowupAssessment::KEY, "status") == "pending"
      return false if run.temporal_workflow_id.blank?

      handle = Paid.temporal_client.workflow_handle(run.temporal_workflow_id)
      status = handle.describe(rpc_options: Temporalio::Client::RPCOptions.new(timeout: 5, override_retry: false)).status
      status == Temporalio::Client::WorkflowExecutionStatus::RUNNING
    rescue Temporalio::Error::RPCError => error
      return false if error.code == Temporalio::Error::RPCError::Code::NOT_FOUND

      Rails.logger.warn(message: "review_verification.owner_unavailable", agent_run_id: run.id, code: error.code)
      AgentRuns::AdmissionInbox.publish(run, "Verification ownership unconfirmed",
        "Paid could not verify whether the original workflow is still running. Check its status before starting another follow-up.")
      true
    end

    # current? can round-trip to GitHub for author trust, so it runs before
    # the run lock to keep that call out of the critical section. The
    # rechecks below stay local, and perform re-runs current? after the
    # assessment as the authoritative gate before any resolution.
    def claim(run, plan)
      observed = run.external_metadata.slice(FollowupAssessment::KEY, RETRY_KEY)
      workflow_id = run.temporal_workflow_id
      return unless current?(run)

      run.with_lock do
        next unless run.temporal_workflow_id == workflow_id && run.external_metadata.slice(FollowupAssessment::KEY, RETRY_KEY) == observed
        unless CostBudgets::Check.call(run.project, agent_run: run, read_only: true).fetch(:allowed)
          AgentRuns::AdmissionInbox.publish(run, "Verification budget exhausted",
            "Review the project cost budget before requesting another verification attempt.")
          next
        end

        state = run.external_metadata.fetch(FollowupAssessment::KEY)
        previous = run.external_metadata[RETRY_KEY].to_h
        attempts = run.external_metadata.dig(RETRY_KEY, "attempts").to_i + 1
        retry_state = previous.merge("attempts" => attempts, "attempted_at" => Time.current.utc.iso8601)
        if plan[:runner] || previous["oom_runner"].present? || previous["oom_runners"].present? || previous["oom_requests"].present?
          oom_runners = FollowupAssessment.oom_attempted_runners(state, previous) + [ plan[:runner] ]
          oom_requests = FollowupAssessment.oom_request_history(state, previous)
          next unless oom_requests

          retry_state.merge!(
            "oom_runner" => plan[:runner] || previous["oom_runner"],
            "oom_runners" => oom_runners.compact.uniq.first(3),
            "oom_requests" => oom_requests
          )
          retry_state["oom_claim_requests"] = state["requests"] if plan[:runner]
        end
        run.update!(external_metadata: run.external_metadata.merge(RETRY_KEY => retry_state))
        state
      end
    end

    def current?(run)
      project = run.project
      pr = run.issue
      return false unless run.status == "no_output" && run.error_message == "no_changes" && run.create_pr_goal?
      return false unless pr&.is_pull_request? && pr.github_number == run.source_pull_request_number && pr.github_state == "open"
      return false if pr.paused? || pr.auto_continue_paused? || pr.held_for_review?
      return false unless project.active? && !project.paused? && !project.scheduler_paused? && !project.account.scheduler_paused?
      return false if project.quality_paused? || pr.escalated_phase?
      return false unless Automation::FeatureActivation.pull_request_feature_enabled?(project:, pull_request: pr, feature: "auto_scan_prs")
      return false unless activation_scannable_prs(project, project.issues.where(id: pr.id)).exists?
      return false unless authorized_for_automation_scan?(project, pr)

      history = AgentRun.pr_history_scope(project:, issue: pr, pr_number: pr.github_number)
      !FollowupAssessment.superseded?(run, history:) && !history.where(status: AgentRun::DEDUP_BLOCKING_STATUSES).exists?
    end
  end
end
