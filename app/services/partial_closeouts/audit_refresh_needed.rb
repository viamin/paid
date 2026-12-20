# frozen_string_literal: true

module PartialCloseouts
  # A queued audit may observe newer evidence than its admission authorized.
  # Preserve that report, then obtain a fresh bounded admission rather than
  # rewriting its captured authority or closing from the obsolete request.
  # @spec STAGED-CLOSEOUT-ADOPTION-015
  class AuditRefreshNeeded
    def self.call(issue:, assessment: Assessment.call(issue), recovery: nil, continuing_recovery: false, recorded_scope: nil)
      return true if assessment.stale?

      recovery ||= RecoveredAuditInput.call(issue:, assessment:, continuing_recovery:)
      # A current packet with a truncated residual has not repaired the
      # recorded incomplete input. It must not schedule another bounded audit.
      return false if recovery.code == :input_incomplete
      # A recorded inventory that is not bound to this intent revision cannot
      # authorize closure, so obtain a current inventory instead. A record
      # without any inventory keeps the refusal below.
      return true if Assessment.provenance_mismatch?(assessment.assessment)
      return true if Assessment.current_inventory?(assessment.assessment) &&
        !Assessment.recorded_scope_complete?(issue:, assessment: assessment.assessment, recorded_scope:)
      return true if binding_repair?(issue:, assessment:)
      return true if recovery.recovered?
      return false unless assessment.closeout_state == "accepted_awaiting_github_closure"
      return false unless SourceClosureDisposition.call(
        issue:, assessment: assessment.assessment, recorded_scope:
      )["disposition"] == SourceClosureDisposition::CLOSE

      signature = Issues::AutoResolveCloseout.authority_signature(issue)
      return false if signature.blank?

      run = AgentRun.where(project: issue.project, issue:)
        .where("reconciliation ? 'assessment'").order(id: :desc).first
      return false unless run&.goal == "analyze_issue" && run.status == "completed" &&
        run.reconciliation["assessment"] == assessment.assessment
      request = run&.continuation_request
      return false unless request && request.project_id == issue.project_id && request.issue_id == issue.id && request.status == "consumed"

      evidence = request.evidence
      evidence["continuation_mode"] == "acceptance_audit" &&
        evidence["closeout_policy_signature"] == signature &&
        evidence["intent_revision"] == Assessment.intent_revision_for(issue) &&
        evidence["source_revision"].present? && evidence["source_revision"] != assessment.current_source_revision
    end

    # A malformed historical completion cannot authorize closure. A fresh
    # report may restore its identities without altering the old assessment.
    # @spec STAGED-CLOSEOUT-ADOPTION-017
    def self.binding_repair?(issue:, assessment: Assessment.call(issue))
      return false unless issue.github_state == "open" && !assessment.stale? &&
        Assessment.input_complete?(assessment.assessment) &&
        assessment.criteria.present? && assessment.criteria.all? { |criterion| criterion["state"] == "satisfied" } &&
        Array(assessment.assessment["gaps"]).empty?

      readiness = CloseoutVerifications::ClosureReadiness.new(issue:, criteria: assessment.criteria.pluck("criterion"))
      return false unless readiness.call.blockers.any? { |blocker| blocker.code == :criterion_not_assessed }

      # Failed, revoked, stale or incomplete evidence cannot qualify merely
      # because the semantic report was optimistic about its other criteria.
      keys = readiness.requirements.map(&:criterion_key)
      CloseoutVerifications::ClosureReadiness.call(issue:, criteria: keys).ready?
    end
  end
end
