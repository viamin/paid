# frozen_string_literal: true

module Tools
  class GetAgentRun < BaseTool
    authorize :show?, ->(args) { run_for(args.fetch(:agent_run_id)) }

    def self.tool_name = "get_agent_run"

    def self.description
      "Get details of an agent run including status, output summary, and timing."
    end

    def self.input_schema
      {
        type: "object",
        properties: {
          agent_run_id: { type: "integer", description: "The agent run ID" }
        },
        required: [ "agent_run_id" ]
      }
    end

    def perform(agent_run_id:)
      run = run_for(agent_run_id)

      {
        id: run.id,
        project_id: run.project_id,
        issue_id: run.issue_id,
        status: run.status,
        goal: run.goal,
        review_reconciliation: ReviewThreads::FollowupAssessment.summary_for(run),
        existing_pr_outcome: ReviewThreads::FollowupAssessment.outcome_for(run),
        agent_type: run.agent_type,
        branch_name: run.branch_name,
        pull_request_url: run.pull_request_url,
        pull_request_number: run.pull_request_number,
        source_pull_request_number: run.source_pull_request_number,
        expected_remote_head_sha: run.expected_remote_head_sha,
        error_message: run.error_message,
        review_execution_diagnostics: review_execution_diagnostics(run),
        workspace_retention: Containers::RetainFailedWorkspace.summary_for(run),
        prepared_review_image: run.external_metadata[ReviewDependencyImages::Selection::KEY],
        prepared_review_capability: run.external_metadata["review_dependency_capability"],
        prepared_review_admission: run.external_metadata[ReviewDependencyImages::AutomaticSelection::KEY],
        assessment_diagnostics: PartialCloseouts::AcceptanceAuditFailure.diagnostic_for(run),
        iterations: run.iterations,
        duration_seconds: run.duration_seconds,
        tokens_input: run.tokens_input,
        tokens_output: run.tokens_output,
        cost_cents: run.cost_cents,
        trigger_type: run.trigger_type,
        started_at: run.started_at,
        completed_at: run.completed_at,
        created_at: run.created_at
      }.merge(maintenance_fields(run)).merge(source_closure_fields(run))
    end

    private

    # @spec REVIEW-RESULT-004
    def review_execution_diagnostics(run)
      return unless run.review_goal?

      run.review_execution_diagnostics.to_h.slice(
        "selected_execution_route", "agent_result_category", "publication_attempted",
        "publication_outcome", "publication_http_status", "publication_error_class", "recorded_at"
      )
    end

    # @spec PARTIAL-CLOSEOUT-045 PARTIAL-CLOSEOUT-061 PARTIAL-CLOSEOUT-060 PARTIAL-CLOSEOUT-066 PARTIAL-CLOSEOUT-072 PARTIAL-CLOSEOUT-073
    def source_closure_fields(run)
      recovery = run.reconciliation.to_h["source_closure_recovery"]
      return {} unless recovery.is_a?(Hash)

      status = PartialCloseouts::SourceClosureRecoveryStatus.for(agent_run: run, actor: user)
      admission = PartialCloseouts::SourceClosureRecovery.operator_admission(agent_run: run, operator: user)
      { source_closure_recovery: recovery.slice(
        "failed_step", "branch_name", "commit_sha", "attempts", "failure_category",
        "next_retry_at", "claimed_at", "recovery_attempt", "automatic_recovery_attempt",
        "operator_recovery_attempt", "assessment_request_count", "last_assessment_request_at", "stop_reason",
        "revision_observation"
      ).merge(
        "state" => status.state,
        "automatic_retry" => status.automatic_retry,
        "automatic_remaining" => status.automatic_remaining,
        "operator_remaining" => status.operator_remaining,
        "admission_reason" => status.admission_reason,
        "action" => status.action,
        "guidance" => status.guidance
      ), source_closure_recovery_admission: {
        allowed: admission.allowed?, reason: admission.reason
      } }
    end

    # @spec MAINT-016 — maintenance context is inspectable through the same
    # authorized surface regardless of the rollout guard.
    def maintenance_fields(run)
      return {} unless run.maintenance_goal?

      {
        maintenance: {
          type: run.maintenance_type,
          objective: run.maintenance_objective,
          recipe_version: run.maintenance_recipe_version,
          scope: run.maintenance_scope,
          scope_kind: run.maintenance_scope_kind,
          guidance: run.maintenance_guidance,
          pinned_revision: run.maintenance_pinned_revision,
          limits: run.maintenance_limits,
          report_only: true,
          report: maintenance_report(run.maintenance_report)
        }
      }
    end

    def maintenance_report(report)
      return nil unless report

      {
        outcome: report.outcome,
        resolved_scope: report.resolved_scope,
        exclusions: report.exclusions,
        completed_checks: report.completed_checks,
        incomplete_checks: report.incomplete_checks,
        evidence: report.evidence,
        findings: report.finding_occurrences.includes(:maintenance_finding).map do |occurrence|
          {
            claim: occurrence.claim, category: occurrence.category, symbols: occurrence.symbols, locations: occurrence.locations,
            supporting_evidence: occurrence.supporting_evidence, contrary_evidence: occurrence.contrary_evidence,
            evidence_source: occurrence.evidence_source, analyzer_provenance: occurrence.analyzer_provenance,
            raw_tool_confidence: occurrence.raw_tool_confidence,
            agent_assessment: occurrence.agent_assessment,
            proposed_action: occurrence.proposed_action, validation_plan: occurrence.validation_plan,
            observed_status: occurrence.observed_status, dismissal_reason: occurrence.maintenance_finding.dismissal_reason,
            verification_disposition: occurrence.verification_disposition, status: occurrence.maintenance_finding.status,
            reassessment_required: occurrence.maintenance_finding.reassessment_required
          }
        end
      }
    end

    def run_for(agent_run_id)
      @runs_by_id ||= {}
      @runs_by_id[agent_run_id] ||= policy_scope(AgentRun).find(agent_run_id)
    end
  end
end
