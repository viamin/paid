# frozen_string_literal: true

module Activities
  # Records the semantic closeout authority before publishing a source PR.
  class AssessSourceClosureActivity < BaseActivity
    activity_name "AssessSourceClosure"
    MAX_ASSESSMENT_TIMEOUT_WITH_FALLBACK = 100

    def execute(input) # @spec PARTIAL-CLOSEOUT-029 PARTIAL-CLOSEOUT-061
      agent_run = AgentRun.find(input.fetch(:agent_run_id))
      return { agent_run_id: agent_run.id, disposition: "track" } unless agent_run.issue

      track_phase(agent_run_id: agent_run.id, phase_key: "assess_source_closure", phase_group: "post", agent_run: agent_run) do
        assessment = agent_run.reconciliation["assessment"] || begin
          PartialCloseouts::SourceClosureRecovery.record_assessment_request!(agent_run: agent_run)
          fallbacks = Llm::AnalyzePartialCloseout.fallback_runner_identifiers_for(agent_run)
          timeout = fallbacks.any? ? MAX_ASSESSMENT_TIMEOUT_WITH_FALLBACK : Llm::AnalyzePartialCloseout::TIMEOUT
          # A measured GLM assessment took 345s. The workflow grants 540s,
          # leaving time after this shared request budget for cleanup/persistence.
          budget = input[:extended_cli_budget] ? { timeout: 480, per_runner_timeout: 420 } : { timeout: timeout }
          result = Llm::AnalyzePartialCloseout.call(agent_run: agent_run,
            fallback_runner_identifiers: fallbacks, **budget)
          PartialCloseouts::Assessment.snapshot(agent_run, result)
        end
        agent_run.update!(reconciliation: agent_run.reconciliation.merge("assessment" => assessment))
        disposition = PartialCloseouts::SourceClosureDisposition.record!(agent_run, assessment: assessment)
        { agent_run_id: agent_run.id, disposition: disposition.fetch("disposition") }
      end
    rescue Llm::AnalyzePartialCloseout::AssessmentFailure => e
      persist_assessment_failure!(agent_run, e.diagnostic)
      category = e.diagnostic.fetch(:category, "transport_error")
      raise Temporalio::Error::ApplicationError.new(
        e.message, { "category" => category }, type: "SourceClosureAssessmentFailure",
        non_retryable: !recoverable_category?(category)
      )
    rescue AgentHarness::ConfigurationError
      persist_assessment_failure!(agent_run, { category: "configuration_unavailable" })
      raise Temporalio::Error::ApplicationError.new(
        "Partial closeout assessment configuration is unavailable. Review the configured runner and retry.",
        { "category" => "configuration_unavailable" },
        type: "SourceClosureAssessmentFailure", non_retryable: true
      )
    end

    private

    # @spec PARTIAL-CLOSEOUT-058
    def persist_assessment_failure!(agent_run, diagnostic)
      diagnostic = PartialCloseouts::AcceptanceAuditFailure.safe_diagnostic(diagnostic)
        .merge("at" => Time.current.iso8601)
      agent_run.with_lock do
        agent_run.update!(reconciliation: agent_run.reconciliation.merge("assessment_failure" => diagnostic))
      end
    end

    def recoverable_category?(category) = Llm::AnalyzePartialCloseout::RECOVERABLE_CATEGORIES.include?(category)
  end
end
