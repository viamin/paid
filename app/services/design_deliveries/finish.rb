# frozen_string_literal: true

module DesignDeliveries
  # Only the ordinary report-only audit and guarded closeout may establish completion.
  # @spec PARTIAL-CLOSEOUT-077
  class Finish
    def self.call(...) = new(...).call

    def initialize(authorization:, client:, scope:)
      @authorization, @client, @scope = authorization, client, scope
    end

    def call
      return :authority_changed unless scope.current?
      return :completed if complete?

      assessment = PartialCloseouts::Assessment.call(issue)
      unless accepted?(assessment)
        return :externally_closed if issue.github_state == "closed"

        request_audit(assessment)
        return assessment.stale? ? :audit_pending : :criteria_incomplete
      end

      result = Issues::ResolveCloseout.call(issue:, actor: authorization.authorized_by,
        reason: rationale(assessment), client:, reconcile_observed_closure: true, authorization_check: -> { scope.current? },
        authorization_metadata: { "design_delivery_authorization_id" => authorization.id,
          "delivered_revision" => authorization.merged_sha })
      return result.code unless result.success?

      authorization.update!(completed_at: Time.current)
      :completed
    end

    private

    attr_reader :authorization, :client, :scope
    def issue = authorization.issue

    def complete?
      return false unless issue.closeout_resolved? && issue.github_state == "closed"

      authorization.update!(completed_at: Time.current)
      true
    end

    def accepted?(assessment)
      run = issue.agent_runs.completed.where(goal: "analyze_issue").order(id: :desc).first
      report_only_audit?(run) && run.reconciliation["assessment"] == assessment.assessment && !assessment.stale? &&
        assessment.closeout_state == "accepted_awaiting_github_closure" &&
        (authorization.reviewed_scope - assessment.criteria.pluck("criterion")).empty? &&
        assessment.criteria.all? { |criterion| Array(criterion["evidence"]).any? { |citation| citation.is_a?(Hash) && citation["label"].present? } }
    end

    def report_only_audit?(run)
      request = run&.continuation_request
      run && request&.status == "consumed" && request.issue_id == issue.id &&
        request.project_id == authorization.project_id && request.evidence["continuation_mode"] == "acceptance_audit"
    end

    def request_audit(assessment)
      return unless assessment.stale?
      source_revision = assessment.current_source_revision
      requests = PartialCloseouts::AutoAudit.acceptance_audit_requests(issue, source_revision)
      return if requests.exists?

      Issues::RequestAcceptanceAudit.call(issue:, actor: authorization.authorized_by, origin: :operator)
    end

    def rationale(assessment)
      evidence = assessment.criteria.map { |criterion| "#{criterion.fetch('criterion')}: #{criterion.fetch('evidence').to_json}" }.join("; ")
      "Design delivery #{authorization.repository}@#{authorization.merged_sha}, authorization ##{authorization.id}. #{evidence}"
    end
  end
end
