# frozen_string_literal: true

module Api
  module V1
    # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-004 OUTCOME-FEEDBACK-009 OUTCOME-FEEDBACK-011
    class OutcomeFeedbackController < BaseController
      before_action -> { require_scope!(:inbox) }

      def create
        project = scoped_project
        authorize project, :show?, policy_class: ProjectPolicy
        feedback = OutcomeFeedbacks::Record.call(account: current_account, project:, author: current_user, **feedback_attributes)
        render json: feedback_payload(feedback), status: :created
      rescue OutcomeFeedbacks::Record::FeatureDisabledError
        render_error(:not_found, :not_found, "The requested resource was not found.")
      rescue OutcomeFeedbacks::Record::InvalidScopeError, ActiveRecord::RecordInvalid => error
        render_error(:unprocessable_content, :validation_failed, error.message)
      end

      def withdraw
        feedback = scoped_feedback
        authorize feedback.project, :show?, policy_class: ProjectPolicy
        render json: feedback_payload(OutcomeFeedbacks::Withdraw.call(feedback:, actor: current_user))
      rescue OutcomeFeedbacks::Withdraw::NotAuthorizedError
        raise Pundit::NotAuthorizedError
      end

      private

      def scoped_project
        policy_scope(Project).find(params.require(:project_id))
      end

      def scoped_feedback
        OutcomeFeedback.for_tenant(current_account).find_by!(public_id: params.require(:id))
      end

      def feedback_attributes
        params.permit(:vote, :target_kind, :feature_intent_id, :criterion_key, :criterion_revision,
          :implementation_revision, :acceptance_revision, :expected_behavior, :observed_behavior)
          .to_h.symbolize_keys.except(:feature_intent_id).merge(feature_intent: feature_intent)
      end

      def feature_intent
        return if params[:feature_intent_id].blank?

        FeatureIntent.joins(:project).merge(policy_scope(Project)).find(params[:feature_intent_id])
      end

      def feedback_payload(feedback)
        feedback.slice("public_id", "target_kind", "criterion_key", "criterion_revision", "vote", "state", "generation",
          "implementation_revision", "acceptance_revision", "expected_behavior", "observed_behavior", "submitted_at", "withdrawn_at")
      end
    end
  end
end
