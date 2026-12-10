# frozen_string_literal: true

module PartialCloseouts
  # Recognizes a bounded audit input that was incomplete when it was assessed
  # and is complete now, against the same source and approved-intent
  # revisions. Recovery is an input fact, not an acceptance: it earns one
  # report-only assessment through the ordinary admission path and never
  # authorizes implementation, closure, or a satisfied criterion.
  # @spec PARTIAL-CLOSEOUT-071
  class RecoveredAuditInput
    # `code` is nil for a recovered input and names the reason the input is
    # not recovered otherwise.
    Result = Data.define(:code, :source_revision, :intent_revision, :previous_reasons, :pr_numbers) do
      def recovered? = code.nil?
    end

    def self.call(...) = new(...).call

    def initialize(issue:, assessment: Assessment.call(issue), continuing_recovery: false)
      @issue = issue
      @assessment = assessment
      @continuing_recovery = continuing_recovery
    end

    def call
      return result(:no_assessment) if assessment.assessment.blank?
      return result(:input_complete) if Assessment.input_complete?(assessment.assessment)
      return result(:source_drift) unless source_bound?
      return result(:intent_drift) unless intent_bound?
      return result(:already_recovered) if recovery_admitted?
      return result(:input_incomplete) unless current_coverage_complete?

      Result.new(code: nil, source_revision:, intent_revision:, previous_reasons:, pr_numbers: affected_pr_numbers)
    end

    private

    attr_reader :issue, :assessment, :continuing_recovery

    # The recorded assessment must describe the same evidence generation and
    # approved intent that exist now. A changed source is a different
    # assessment, not a recovered one.
    def source_bound?
      assessment.source_revision.present? && assessment.source_revision == assessment.current_source_revision
    end

    def intent_bound?
      assessment.intent_revision.present? && assessment.intent_revision == Assessment.intent_revision_for(issue)
    end

    # One recovered packet earns one bounded assessment. A bounded retry
    # continues its own chain instead of opening a second one.
    def recovery_admitted?
      return false if continuing_recovery

      IssueContinuationRequest.where(issue:)
        .where("evidence->'recovered_input'->>'source_revision' = ?", source_revision)
        .where("evidence->'recovered_input'->>'intent_revision' = ?", intent_revision)
        .exists?
    end

    def current_coverage_complete?
      coverage = AuditEvidence.current_coverage(issue)
      coverage["complete"] == true && Array(coverage["reasons"]).empty?
    end

    def source_revision = assessment.source_revision

    def intent_revision = assessment.intent_revision

    def previous_reasons
      Array(input_coverage["reasons"]).map(&:to_s)
    end

    # The merged PR identities the incomplete input named. A legacy
    # reason-only record recovers them from the same tenant-bound evidence
    # under the former description limit.
    def affected_pr_numbers
      components = Array(input_coverage["components"]).filter_map { |component| component["pr_number"] if component.is_a?(Hash) }
      return components.uniq if components.any?

      AuditEvidence.legacy_truncated_pr_bodies_for(issue, Issues::CloseoutEvidence.call(issue))
        .filter_map { |component| component["pr_number"] }
    end

    def input_coverage
      @input_coverage ||= assessment.assessment["input_coverage"].is_a?(Hash) ? assessment.assessment["input_coverage"] : {}
    end

    def result(code)
      Result.new(code:, source_revision:, intent_revision:, previous_reasons:, pr_numbers: [])
    end
  end
end
