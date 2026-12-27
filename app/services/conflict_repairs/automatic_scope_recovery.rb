# frozen_string_literal: true

module ConflictRepairs
  # @spec AUTO-MERGE-015
  class AutomaticScopeRecovery
    METADATA_KEY = "automatic_scope_recovery"
    MAX_EXECUTION_ATTEMPTS = 3
    EXECUTION_WINDOW = 15.minutes

    def self.call(project:, issue:, head_sha:, base_sha:)
      run = AgentRun.where(project:, issue:, goal: "create_pr", focus: "merge_conflict",
        trigger_type: "automatic", source_pull_request_number: issue.github_number, result_commit_sha: head_sha).order(id: :desc).first
      return unless run && head_sha.present? && base_sha.present?

      issue.with_lock do
        run.with_lock do
          request = run.external_metadata[METADATA_KEY]
          actor = request.is_a?(Hash) ? User.find_by(id: request["requested_by_id"]) : run.settings_user
          return unless allowed?(run, actor)
          return unless ScopeRecoveryConsumers.ready?
          return reconcile_finished_delivery(run, request) if request.is_a?(Hash) && request["status"] == "running"

          evidence_base = request.is_a?(Hash) ? request["base_sha"] : base_sha
          return unless unavailable?(run, head_sha, evidence_base)
          return recover_delivery(run, request, head_sha, base_sha) unless request.nil?
          return unless followup_available?(project, issue)

          job = ReassessAutomaticConflictScopeJob.new(run.id)
          admitted_at = Time.current
          metadata = { "job_id" => job.job_id, "requested_by_id" => actor.id,
            "head_sha" => head_sha, "base_sha" => base_sha, "status" => "queued", "admitted_at" => admitted_at.iso8601,
            "deadline_at" => (admitted_at + EXECUTION_WINDOW).iso8601,
            "attempts_consumed" => 0, "max_execution_attempts" => MAX_EXECUTION_ATTEMPTS, "attempts" => [] }
          run.update!(external_metadata: run.external_metadata.merge(METADATA_KEY => metadata))
          issue.update!(pr_followup_count: issue.pr_followup_count + 1)
          raise ActiveJob::EnqueueError, "Scope recovery enqueue aborted" unless job.enqueue
        end
      end
    end

    def self.allowed?(run, actor)
      project = run.project.reload
      issue = run.issue.reload
      return false unless actor && AgentRunPolicy.new(actor.reload, run).retry?
      return false unless ReassessScope.reassessable_producer?(run) && run.external_metadata["pre_run_head_sha"].present?
      return false unless project.active?
      return false if project.paused? || project.scheduler_paused? || project.quality_paused? || project.account.reload.scheduler_paused? || issue.paused?
      return false unless issue.trusted? && issue.github_state == "open" && issue.pr_review_phase != "escalated"
      return false if issue.held_for_review?
      return false if ExecutionControl.enabled.where(scope: "global").exists? ||
        ExecutionControl.enabled.where(scope: "account", account_id: project.account_id).exists? ||
        ExecutionControl.enabled.where(scope: "project", project_id: project.id).exists?
      return false if AgentRun.where(project:, source_pull_request_number: run.source_pull_request_number,
        status: AgentRun::UNFINISHED_STATUSES).exists?
      return false unless project.auto_fix_merge_conflicts? && Automation::Configuration::AutoContinue.from_project(project).enabled?
      return false unless Automation::EffectivePolicy.call(project:, phase: Automation::Phases.for_capability("auto_fix_merge_conflicts"), work_item: issue, trigger: :automatic).permitted?
      return false unless CostBudgets::Check.call(project, agent_run: run)[:allowed]
      return true if project.pr_escalation_limits_suspended?

      limit = issue.pr_auto_continue_token_limit_effective_limit(project.max_pr_auto_continue_tokens)
      AgentRun.pr_auto_continue_tokens_used(project:, issue:, pr_number: issue.github_number) < limit
    rescue ActiveRecord::RecordNotFound
      false
    end

    def self.unavailable?(run, head_sha, base_sha)
      original = run.external_metadata["conflict_repair_scope_assessment"]
      return false if original.is_a?(Hash) && original["status"].in?(%w[approved rejected])
      return false if ConflictRepairScopeEvidence.where(agent_run: run, result_sha: head_sha,
        status: %w[approved rejected]).exists?

      evidence = ConflictRepairScopeEvidence.current_for(agent_run: run, head_sha:, integration_base_sha: base_sha)
      return evidence.status == "unavailable" if evidence

      # An unavailable assessment can justify gathering fresh evidence for the
      # same repair on a newer base. Only the new range can authorize merging.
      return false unless original.is_a?(Hash) && original["status"] == "unavailable"
      return false if original.key?("base_sha") && original["base_sha"] != run.external_metadata["pre_run_head_sha"]

      return false unless original["head_sha"] == head_sha && original.key?("integration_base_sha")

      original["integration_base_sha"].present? || original["base_sha"].present?
    end

    def self.finished_delivery(run, request)
      delivery = GoodJob::Job.where.not(finished_at: nil).lock("FOR UPDATE SKIP LOCKED").find_by(
        id: request["job_id"], active_job_id: request["job_id"], job_class: "ReassessAutomaticConflictScopeJob")
      return unless delivery && !delivery.running?
      return unless delivery.serialized_params["arguments"] == [ run.id ]

      delivery
    end

    def self.reconcile_finished_delivery(run, request)
      return unless request["head_sha"] == run.result_commit_sha && request["base_sha"].present?
      return unless finished_delivery(run, request)

      evidence = ConflictRepairScopeEvidence.current_for(agent_run: run, head_sha: request["head_sha"],
        integration_base_sha: request["base_sha"])
      resolved = request.merge("status" => evidence&.status || "failed",
        "reason" => evidence&.explanation || "delivery_finished_without_evidence", "updated_at" => Time.current.iso8601)
      run.update!(external_metadata: run.external_metadata.merge(METADATA_KEY => resolved))
      nil
    end

    def self.recover_delivery(run, request, head_sha, base_sha)
      return unless request.is_a?(Hash) && request["status"] == "queued" && request["head_sha"] == head_sha
      return if request["delivery_recovery"].present?

      delivery = finished_delivery(run, request)
      return unless delivery&.error.to_s.start_with?("ActiveJob::UnknownJobClassError:")

      job = ReassessAutomaticConflictScopeJob.new(run.id)
      recovered = request.merge("job_id" => job.job_id, "base_sha" => base_sha, "delivery_recovery" => {
        "job_id" => delivery.active_job_id, "error_class" => "ActiveJob::UnknownJobClassError", "failed_at" => delivery.finished_at.iso8601,
        "head_sha" => request["head_sha"], "base_sha" => request["base_sha"], "recovered_at" => Time.current.iso8601
      })
      run.update!(external_metadata: run.external_metadata.merge(METADATA_KEY => recovered))
      raise ActiveJob::EnqueueError, "Scope recovery redelivery aborted" unless job.enqueue
    end

    def self.followup_available?(project, issue)
      project.pr_escalation_limits_suspended? || project.max_pr_followup_runs <= 0 || issue.pr_followup_count < project.max_pr_followup_runs
    end
  end
end
