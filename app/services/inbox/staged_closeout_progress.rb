# frozen_string_literal: true

module Inbox
  # Read-only detail projection; ordinary queue/count queries do not call it.
  # @spec STAGED-CLOSEOUT-ADOPTION-014 STAGED-CLOSEOUT-ADOPTION-016
  class StagedCloseoutProgress
    MAX_RECORDS = 8

    def self.call(...) = new(...).call

    def initialize(issue:)
      @issue = issue.is_pull_request? ? issue.parent_issue : issue
      @issue = nil unless @issue&.project_id == issue.project_id
    end

    def call
      return [] unless issue && requirements.any?

      [ verification, audit, closure ]
    end

    private

    attr_reader :issue

    def readiness
      @readiness ||= CloseoutVerifications::ClosureReadiness.new(
        issue:, criteria: assessment.criteria.pluck("criterion"), records:
      )
    end
    def requirements = readiness.requirements
    def ready? = (@result ||= readiness.call).ready?
    def assessment
      @assessment ||= PartialCloseouts::Assessment.new(issue, closeout_verification_evidence: records).call
    end
    def records = @records ||= CloseoutVerifications::Evidence.records_for(issue, runs:)
    def runs
      @runs ||= issue.agent_runs.where(goal: AgentRun::CLOSEOUT_VERIFICATION_GOAL, synthetic: true)
        .select(*CloseoutVerifications::Evidence::PLUCK_COLUMNS, :status, :external_metadata, :container_id, :worktree_path)
        .order(id: :desc).to_a
    end
    def runs_by_mapping_id = @runs_by_mapping_id ||= runs.group_by(&:closeout_mapping_id)
    def mapping_runs(mapping) = runs_by_mapping_id.fetch(mapping.id, [])
    def latest_run(mapping) = mapping_runs(mapping).first
    def current_runs = requirements.filter_map { |mapping| latest_run(mapping) }
    def current_records = current_runs.filter_map { |run| records.find { |record| record["verification_run_id"] == run.id } }

    def verification
      state = if issue.paused?
        "blocked"
      elsif current_runs.any? { |run| run.status == "running" }
        "current"
      elsif current_runs.any? { |run| run.status == "queued" }
        "waiting"
      elsif ready?
        "complete"
      elsif current_records.any? { |record| !record["current"] }
        "stale"
      else
        "blocked"
      end
      action = if issue.paused?
        "Unpause the source issue to allow verification to start or resume."
      elsif current_runs.any? { |run| run.status == "queued" && run.external_metadata.dig("closeout_capacity", "reason").present? }
        "Wait for execution capacity; the next scheduled sweep will recheck this queued attempt."
      elsif state.in?(%w[current waiting])
        "Wait for the current verification run to finish."
      elsif ready?
        "Wait for acceptance assessment; collected evidence alone does not close the issue."
      else
        retry_action || readiness.call.blockers.first&.next_action
      end
      milestone("closeout_verification", "Acceptance verification", state,
        requirements.first(MAX_RECORDS).map { |mapping| verification_evidence(mapping) }, action)
    end

    def retry_action
      states = requirements.map do |mapping|
        run = latest_run(mapping)
        record = records.find { |candidate| candidate["verification_run_id"] == run&.id }
        CloseoutVerifications::RetryPolicy.for(mapping:, run:, history: mapping_runs(mapping),
          current_result: record || {})
      end
      if states.any? { |state| state.reason == "cleanup_required" }
        "Resolve the incomplete environment cleanup before another verification attempt."
      elsif states.any? { |state| state.reason == "failure_diagnosis_required" }
        "Diagnose the failed check and repair its cause before another attempt; remaining allowance alone does not retry it."
      elsif states.any? { |state| state.reason == "failure_repair_required" }
        "Resolve the recorded setup action; scheduled admission will recheck capability before a reviewed retry."
      elsif states.any? { |state| state.reason.in?(%w[renewal_evidence_unavailable renewal_evidence_invalid]) }
        "Inspect the recorded evidence and repair its missing or changed bindings before renewal."
      elsif states.any? { |state| state.reason.in?(%w[retry_exhausted failure_retry_exhausted]) }
        "Inspect the verification history and review the mapping; its approved attempt allowance is exhausted."
      elsif states.any? { |state| state.reason == "renewal_exhausted" }
        "Inspect the expired evidence and review the mapping; its approved renewal allowance is exhausted."
      elsif states.any? { |state| state.reason == "retry_cancelled" }
        "Review the cancelled verification and its mapping before authorizing further work."
      elsif states.any? { |state| state.reason == "retry_backoff" }
        "Wait for the retry backoff; the next scheduled sweep will recheck eligibility."
      end
    end

    def verification_evidence(mapping)
      run = latest_run(mapping)
      record = records.find { |candidate| candidate["verification_run_id"] == run&.id }
      retry_state = CloseoutVerifications::RetryPolicy.for(mapping:, run:, history: mapping_runs(mapping),
        current_result: record || {})
      { source: "closeout_verification", criterion: mapping.criterion_key.truncate(500),
        run_state: run&.status || "waiting", run_id: run&.id,
        revision: (run&.closeout_target_revision.presence || run&.base_commit_sha).to_s.truncate(250),
        environment: mapping.environment_class.presence || "isolated checkout", outcome: record&.fetch("outcome", nil),
        attempt: CloseoutVerifications::RetryPolicy.separate_budgets?(mapping) ? retry_state.failure_attempts : retry_state.attempts,
        maximum_attempts: retry_state.max_attempts,
        retry_reason: retry_state.reason, retry_eligible_after: retry_state.eligible_after&.utc&.iso8601,
        capacity_reason: run&.external_metadata&.dig("closeout_capacity", "reason")&.to_s&.truncate(150),
        observed_values: observed_values(record),
        observed_at: record&.fetch("hosted_observed_at", nil),
        completed_at: record&.fetch("completed_at", nil), expires_at: record&.fetch("expires_at", nil) }.compact
    end

    def observed_values(record)
      return hosted_values(record) if record && record["kind"] == "hosted_ci"

      values = record&.fetch("measurement_result", nil)
      values.is_a?(Hash) ? values.except("project_scope") : values
    end

    # @spec HOSTED-CI-EVIDENCE-008 HOSTED-CI-EVIDENCE-010
    def hosted_values(record)
      hosted = record["hosted_ci"].is_a?(Hash) ? record["hosted_ci"] : {}
      summary = [ hosted["summary"], hosted["report_observations"] ].find { |value| value.is_a?(Hash) && value.present? } || {}
      workflow = hosted["workflow"].is_a?(Hash) ? hosted["workflow"] : {}
      context = summary["context"].is_a?(Hash) ? summary["context"] : {}
      hosted.slice("provider_outcome", "coverage_outcome", "collection_reason")
        .merge(workflow.slice("run_id", "attempt"))
        .merge("source_head_sha" => workflow["expected_head_sha"], "tested_candidate_sha" => context["candidate_sha"])
        .merge(summary.slice("example_count", "passed_example_count", "failed_example_count", "pending_count", "errors_outside_of_examples_count"))
        .compact.presence
    end

    def audit
      state = if audit_in_flight?
        "waiting"
      elsif assessment.stale?
        "stale"
      elsif assessment.closeout_state == "accepted_awaiting_github_closure" && ready?
        "complete"
      else
        "blocked"
      end
      evidence = assessment.criteria.first(MAX_RECORDS).map do |criterion|
        { source: "acceptance_audit", criterion: criterion["criterion"].to_s.truncate(500),
          outcome: assessment.stale? ? "stale" : criterion["state"] }
      end
      milestone("acceptance_audit", "Acceptance audit", state, evidence,
        audit_action(state))
    end

    def audit_in_flight?
      issue.agent_runs.where(goal: "analyze_issue", status: AgentRun::AUTO_PICK_BLOCKING_STATUSES).exists?
    end

    def audit_action(state)
      return if state == "complete"
      return "Wait for the current acceptance audit to finish." if state == "waiting"
      return "Collect current required verification evidence before requesting acceptance assessment." unless ready?

      "Request a current acceptance audit covering every required criterion and remaining gap."
    end

    def closure
      state = if issue.github_state == "closed"
        "complete"
      elsif ready? && assessment.closeout_state == "accepted_awaiting_github_closure"
        "current"
      else
        "waiting"
      end
      milestone("source_closure", "Source issue closure", state,
        [ { source: "github", outcome: issue.github_state, url: issue.github_html_url } ],
        state == "complete" ? nil : "Close on GitHub only after current acceptance and the applicable closure policy permit it.")
    end

    def milestone(id, label, state, evidence, next_action)
      ProgressProjection::Milestone.new(id:, label:, state:, evidence:, next_action:)
    end
  end
end
