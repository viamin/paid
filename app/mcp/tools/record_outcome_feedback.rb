# frozen_string_literal: true

module Tools
  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-004 OUTCOME-FEEDBACK-009 OUTCOME-FEEDBACK-011
  class RecordOutcomeFeedback < BaseTool
    authorize :show?, ->(args) { project_for(args.fetch(:project_id)) }, policy_class: ProjectPolicy

    def self.tool_name = "record_outcome_feedback"
    def self.write_operation? = true

    def self.description
      "Record a user's positive or negative outcome feedback for a project, feature, or acceptance criterion. This never authorizes execution or release."
    end

    def self.input_schema
      {
        type: "object",
        properties: {
          project_id: { type: "integer" }, vote: { type: "string", enum: OutcomeFeedback::VOTES },
          target_kind: { type: "string", enum: OutcomeFeedback::TARGET_KINDS }, feature_intent_id: { type: "integer" },
          criterion_key: { type: "string" }, criterion_revision: { type: "string" },
          implementation_revision: { type: "string" }, acceptance_revision: { type: "string" },
          expected_behavior: { type: "string" }, observed_behavior: { type: "string" },
          confirmed: { type: "boolean", description: "Must be true to execute this write operation" }
        }, required: %w[project_id vote target_kind confirmed]
      }
    end

    def perform(project_id:, vote:, target_kind:, confirmed: false, feature_intent_id: nil, **attributes)
      raise ArgumentError, "Confirmation required: set confirmed=true to record outcome feedback" unless confirmed

      project = project_for(project_id)
      feedback = OutcomeFeedbacks::Record.call(
        account: user.account, project:, author: user, vote:, target_kind:, feature_intent: feature_intent_for(project, feature_intent_id), **attributes
      )
      feedback.slice("public_id", "vote", "state", "generation", "submitted_at")
    end

    private

    def project_for(project_id)
      policy_scope(Project).find(project_id)
    end

    def feature_intent_for(project, feature_intent_id)
      return if feature_intent_id.blank?

      project.feature_intents.find(feature_intent_id)
    end
  end
end
