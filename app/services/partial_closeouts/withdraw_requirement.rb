# frozen_string_literal: true

require "digest"

module PartialCloseouts
  # An owner decision changes requirements; it does not attest missing evidence.
  # @spec PARTIAL-CLOSEOUT-072
  class WithdrawRequirement
    Result = Data.define(:outcome, :remaining_occurrences)

    def self.call(...) = new(...).call

    def initialize(notification:, actor:, prerequisite_identity:, expected_intent_revision:, reason:)
      @notification = notification
      @actor = actor
      @identity = prerequisite_identity.to_s
      @expected_revision = expected_intent_revision
      @reason = reason.to_s.strip
    end

    def call
      issue = notification.subject
      raise ArgumentError, "prerequisite must belong to an issue" unless issue.is_a?(Issue)

      issue.with_lock do
        notification.with_lock do
          authorize!(issue)
          raise ArgumentError, "issue intent changed" unless expected_revision == Assessment.intent_revision_for(issue)
          raise ArgumentError, "withdrawal reason is required" if reason.blank?
          return already_released_result if already_released?

          PrerequisiteOccurrences.upgrade!(notification)
          occurrences = PrerequisiteOccurrences.for(notification)
          unless occurrences.all? { |item| item.is_a?(Hash) && item["identity"].is_a?(String) && item["identity"].present? }
            raise ArgumentError, "prerequisite occurrences are malformed"
          end
          occurrence = occurrences.find { |item| item["identity"] == identity }
          return already_released_result if !occurrence && withdrawn_occurrences.any? { |item| item["identity"] == identity }
          raise ArgumentError, "prerequisite occurrence is no longer current" unless occurrence

          withdraw!(issue, occurrences, occurrence)
        end
      end
    end

    private

    attr_reader :notification, :actor, :identity, :expected_revision, :reason

    def authorize!(issue)
      allowed = actor && notification.subject == issue && notification.account_id == issue.project.account_id &&
        actor.account_id == notification.account_id && issue.project.effective_owner&.id == actor.id &&
        ProjectPolicy.new(actor, issue.project).update?
      raise Pundit::NotAuthorizedError, "Only the project owner may withdraw a requirement" unless allowed
      raise ArgumentError, "not a prerequisite notification" unless notification.source == PREREQUISITE_NOTIFICATION_SOURCE
    end

    def already_released?
      return false unless notification.resolved_at.present?
      return already_withdrawn? if notification.metadata["released_by"] == "owner_requirement_withdrawn"

      notification.metadata["released_by"].in?(Notification::PREREQUISITE_RELEASE_REASONS)
    end

    def withdrawn_occurrences = Array(notification.metadata["withdrawn_prerequisites"])

    def already_withdrawn?
      withdrawn_occurrences.any? { |item| item["identity"] == identity }
    end

    def already_released_result
      outcome = already_withdrawn? ? :already_withdrawn : :already_released
      Result.new(outcome:, remaining_occurrences: PrerequisiteOccurrences.for(notification).size)
    end

    def withdraw!(issue, occurrences, occurrence)
      remaining = occurrences.reject { |item| item["identity"] == identity }
      audit = Audit::RecordEvent.call(action: "issue.updated", actor:, subject: issue, metadata: {
        notification_id: notification.id, decision: "owner_requirement_withdrawn",
        prerequisite_identities: occurrences.map { |item| item.fetch("identity") }.sort,
        withdrawn_identity: identity, intent_revision: expected_revision, reason:
      })
      decision = { "actor_id" => actor.id, "audit_event_id" => audit.id, "reason" => reason,
                   "intent_revision" => expected_revision }
      metadata = notification.metadata.except("released_by", "released_at", "owner_decision", "workflow").merge(
        "prerequisites" => remaining,
        "prerequisite_identity" => Digest::SHA256.hexdigest(JSON.generate(remaining.map { |item| item.fetch("identity") }.sort)),
        "withdrawn_prerequisites" => withdrawn_occurrences + [ occurrence.merge("withdrawal" => decision) ]
      )
      workflows = remaining.filter_map { |item| item["workflow"] }.uniq
      metadata["workflow"] = workflows.sole if workflows.one? && remaining.all? { |item| item["workflow"] == workflows.sole }
      if remaining.empty?
        metadata.merge!("released_by" => "owner_requirement_withdrawn", "released_at" => Time.current.iso8601,
          "owner_decision" => decision)
      end
      notification.update!(metadata:, resolved_at: remaining.empty? ? (notification.resolved_at || Time.current) : nil)
      Result.new(outcome: remaining.empty? ? :released : :still_blocked, remaining_occurrences: remaining.size)
    end
  end
end
