# frozen_string_literal: true

module Tools
  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-009
  class WithdrawOutcomeFeedback < BaseTool
    authorize :show?, ->(args) { feedback_for(args.fetch(:public_id)).project }, policy_class: ProjectPolicy

    def self.tool_name = "withdraw_outcome_feedback"
    def self.write_operation? = true

    def self.description
      "Withdraw the current user's outcome feedback without deleting its preserved history."
    end

    def self.input_schema
      {
        type: "object",
        properties: {
          public_id: { type: "string", format: "uuid" },
          confirmed: { type: "boolean", description: "Must be true to execute this write operation" }
        },
        required: %w[public_id confirmed]
      }
    end

    def perform(public_id:, confirmed: false)
      raise ArgumentError, "Confirmation required: set confirmed=true to withdraw outcome feedback" unless confirmed

      feedback = feedback_for(public_id)
      OutcomeFeedbacks::Withdraw.call(feedback:, actor: user).slice("public_id", "state", "withdrawn_at")
    end

    private

    def feedback_for(public_id)
      OutcomeFeedback.for_tenant(user.account).find_by!(public_id:)
    end
  end
end
