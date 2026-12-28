# frozen_string_literal: true

require "digest"

module PartialCloseouts
  # Read-only dequeue recheck for a delegated source-retained implementation
  # continuation. Scheduling records the ActionPlan audit; repeated queue
  # passes compare that pinned admission with current authority instead.
  # @spec PARTIAL-CLOSEOUT-075
  class ImplementationAuthority
    ACTION = "bounded_implementation_choice"
    REQUIRED_AUTHORITY_KEYS = %w[
      action source_revision intent_revision acceptance_revision evidence_revision
      gap_identity policy_signature posture_level enabled_action_class lineage
    ].freeze
    REQUIRED_EVIDENCE_KEYS = ProjectDelegation::ActionPlan::REQUIRED_EVIDENCE.fetch(ACTION).freeze

    def self.call(...) = new(...).permitted?

    def self.gap_identity(gap:, source_revision:, intent_revision:)
      payload = {
        "gap" => gap.deep_stringify_keys.sort.to_h,
        "intent_revision" => intent_revision,
        "source_revision" => source_revision
      }
      Digest::SHA256.hexdigest(payload.to_json)
    end

    def initialize(issue:, request:)
      @issue = issue
      @request = request
    end

    def permitted?
      return false unless authority_complete? && evidence_complete?
      return false unless revisions_current? && gap_identity_current?
      return false unless posture_current? && lineage_current?

      effective_policy.permitted?
    end

    private

    attr_reader :issue, :request

    def admission
      @admission ||= request.evidence["partial_closeout_continuation_admission"].to_h.deep_stringify_keys
    end

    def authority
      @authority ||= admission["authority"].to_h.deep_stringify_keys
    end

    def evidence
      @evidence ||= admission["action_plan_evidence"].to_h.deep_stringify_keys
    end

    def authority_complete?
      REQUIRED_AUTHORITY_KEYS.all? { |key| authority[key].present? } &&
        authority["action"] == ACTION && authority["enabled_action_class"] == ACTION
    end

    def evidence_complete?
      REQUIRED_EVIDENCE_KEYS.all? { |key| evidence[key].present? } &&
        (ProjectDelegation::ActionPlan::RESERVED_KEYS & evidence.keys).empty?
    end

    def revisions_current?
      authority["source_revision"] == Assessment.source_revision_for(issue) &&
        authority["intent_revision"] == Assessment.intent_revision_for(issue) &&
        authority["evidence_revision"] == authority["source_revision"] &&
        authority["acceptance_revision"] == Automation::DelegatedActionAdmission.acceptance_revision_for(assessment)
    end

    def gap_identity_current?
      gaps = Array(assessment.assessment["gaps"])
      return false unless gaps.one? && source_retained_agent_gap?(gaps.sole)

      authority["gap_identity"] == self.class.gap_identity(
        gap: gaps.sole, source_revision: authority["source_revision"], intent_revision: authority["intent_revision"]
      )
    end

    def source_retained_agent_gap?(gap)
      gap.is_a?(Hash) && gap["kind"] == "agent" && gap["retain_on_source"] == true
    end

    def posture_current?
      posture.bounded_delivery? && posture.enabled_action_classes.include?(ACTION) &&
        authority["posture_level"] == posture.level && authority["policy_signature"] == posture.policy_signature
    end

    def lineage_current?
      authority["lineage"].is_a?(Array) &&
        authority["lineage"].map(&:to_i).sort == Automation::DelegatedActionAdmission.lineage_issue_ids(issue)
    end

    def assessment
      @assessment ||= Assessment.call(issue)
    end

    def posture
      @posture ||= ProjectDelegation::Posture.resolve(issue.project.reload)
    end

    def effective_policy
      @effective_policy ||= Automation::EffectivePolicy.call(
        project: issue.project, phase: Automation::Phases::CODING, work_item: issue,
        trigger: :automatic, delegated_action: ACTION
      )
    end
  end
end
