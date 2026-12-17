# frozen_string_literal: true

module OutcomeFeedbacks
  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-002 OUTCOME-FEEDBACK-011
  class Withdraw
    class NotAuthorizedError < Pundit::NotAuthorizedError; end

    def self.call(...) = new(...).call

    def initialize(feedback:, actor:)
      @feedback = feedback
      @actor = actor
    end

    def call
      raise NotAuthorizedError, "Only the feedback author may withdraw it" unless feedback.author_id == actor.id

      feedback.author.with_lock do
        feedback.lock!
        return feedback if feedback.withdrawn?

        feedback.update!(state: "withdrawn", withdrawn_at: Time.current)
        feedback.histories.create!(history_attributes)
        feedback
      end
    end

    private

    attr_reader :actor, :feedback

    def history_attributes
      {
        account: feedback.account, project: feedback.project, actor:, event: "withdrawn", vote: feedback.vote,
        expected_behavior: feedback.expected_behavior, observed_behavior: feedback.observed_behavior,
        implementation_revision: feedback.implementation_revision, acceptance_revision: feedback.acceptance_revision,
        occurred_at: Time.current
      }
    end
  end
end
