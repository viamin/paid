# frozen_string_literal: true

module OutcomeFeedbacks
  # @spec OUTCOME-FEEDBACK-001 OUTCOME-FEEDBACK-002 OUTCOME-FEEDBACK-004 OUTCOME-FEEDBACK-005 OUTCOME-FEEDBACK-011
  class Record
    class FeatureDisabledError < StandardError; end
    class InvalidScopeError < ArgumentError; end

    def self.call(...) = new(...).call

    def initialize(account:, project:, author:, vote:, target_kind:, feature_intent: nil, criterion_key: nil,
      criterion_revision: nil, implementation_revision: nil, acceptance_revision: nil, expected_behavior: nil,
      observed_behavior: nil)
      @account = account
      @project = project
      @author = author
      @vote = vote.to_s
      @target_kind = target_kind.to_s
      @feature_intent = feature_intent
      @criterion_key = optional_string(criterion_key, :criterion_key)
      @criterion_revision = optional_string(criterion_revision, :criterion_revision)
      @implementation_revision = optional_string(implementation_revision, :implementation_revision)
      @acceptance_revision = optional_string(acceptance_revision, :acceptance_revision)
      @expected_behavior = optional_string(expected_behavior, :expected_behavior)
      @observed_behavior = optional_string(observed_behavior, :observed_behavior)
    end

    def call
      validate_access!
      raise FeatureDisabledError, "Outcome feedback is not enabled for this project" unless FeatureFlags.enabled?(:outcome_feedback, project:)

      author.with_lock { record! }
    rescue ActiveRecord::RecordNotUnique
      retry_duplicate_submission
    end

    private

    attr_reader :acceptance_revision, :account, :author, :criterion_key, :criterion_revision, :expected_behavior,
      :feature_intent, :implementation_revision, :observed_behavior, :project, :target_kind, :vote

    def optional_string(value, field)
      raise InvalidScopeError, "#{field} must be a string" unless value.nil? || value.is_a?(String)

      value.presence
    end

    def record!
      current = active_feedback.lock.first
      return current if current && same_submission?(current)

      withdraw!(current) if current
      create_feedback!(next_generation)
    end

    def retry_duplicate_submission
      duplicate = active_feedback.first
      return duplicate if duplicate && same_submission?(duplicate)

      raise
    end

    def active_feedback
      feedback_scope.where(state: "active")
    end

    def feedback_scope
      OutcomeFeedback.where(account:, project:, author:, target_kind:, target_key:)
    end

    def create_feedback!(generation)
      feedback = OutcomeFeedback.create!(attributes(generation))
      record_history!(feedback, "submitted")
      feedback
    end

    def withdraw!(feedback)
      feedback.update!(state: "withdrawn", withdrawn_at: Time.current)
      record_history!(feedback, "withdrawn")
    end

    def record_history!(feedback, event)
      feedback.histories.create!(history_attributes(feedback, event))
    end

    def attributes(generation)
      {
        account:, project:, author:, feature_intent:, target_kind:, target_key:, criterion_key:, criterion_revision:,
        vote:, expected_behavior:, observed_behavior:, implementation_revision:, acceptance_revision:, generation:,
        state: "active", submitted_at: Time.current
      }
    end

    def history_attributes(feedback, event)
      {
        account:, project:, actor: author, event:, vote: feedback.vote,
        expected_behavior: feedback.expected_behavior, observed_behavior: feedback.observed_behavior,
        implementation_revision: feedback.implementation_revision, acceptance_revision: feedback.acceptance_revision,
        occurred_at: Time.current
      }.compact
    end

    def next_generation
      feedback_scope.maximum(:generation).to_i + 1
    end

    def same_submission?(feedback)
      feedback.vote == vote && feedback.expected_behavior == expected_behavior &&
        feedback.observed_behavior == observed_behavior && feedback.implementation_revision == implementation_revision &&
        feedback.acceptance_revision == acceptance_revision
    end

    def target_key
      case target_kind
      when "project" then "project"
      when "feature" then "feature:#{feature_intent.id}"
      when "criterion" then JSON.generate([ feature_intent.id, criterion_key, criterion_revision ])
      end
    end

    def validate_access!
      raise InvalidScopeError, "Project must belong to the feedback account" unless project.account_id == account.id
      raise InvalidScopeError, "Author must belong to the feedback account" unless author.account_id == account.id
      raise InvalidScopeError, "Vote is invalid" unless OutcomeFeedback::VOTES.include?(vote)
      raise InvalidScopeError, "Target kind is invalid" unless OutcomeFeedback::TARGET_KINDS.include?(target_kind)
      validate_target!
    end

    def validate_target!
      return if target_kind == "project" && feature_intent.blank? && criterion_key.blank? && criterion_revision.blank?

      raise InvalidScopeError, "Feature must belong to the feedback project" unless feature_intent&.project_id == project.id
      return if target_kind == "feature" && criterion_key.blank? && criterion_revision.blank?
      return if target_kind == "criterion" && criterion_key.present? && criterion_revision.present?

      raise InvalidScopeError, "Feedback target does not match its selected scope"
    end
  end
end
