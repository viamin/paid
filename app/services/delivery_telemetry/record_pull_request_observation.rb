# frozen_string_literal: true

module DeliveryTelemetry
  # @spec DELIVERY-TELEMETRY-006
  class RecordPullRequestObservation
    def self.subject_key(project_id, number)
      "delivery-pr:#{project_id}:#{number}"
    end

    def self.call(issue:, head_sha:, outcome:, details:)
      return if head_sha.blank?

      subject_key = subject_key(issue.project_id, issue.github_number)
      events = InboxHistoryEvent.for_subject(account: issue.project.account, subject_key:).where(project: issue.project)
      previous = events.newest_first.first
      details = details.as_json
      return if previous && previous.revision == head_sha && previous.result == outcome && previous.metadata == details

      fingerprint = Digest::SHA256.hexdigest([ previous&.id, head_sha, outcome, details ].to_json)
      events.find_or_create_by!(event_key: fingerprint) do |event|
        event.assign_attributes(revision: head_sha, result: outcome, metadata: details,
          occurred_at: Time.current, actor_label: "Paid", source: "paid")
      end
    rescue ActiveRecord::RecordNotUnique
      # Concurrent observation of the same transition.
      nil
    rescue ActiveRecord::ActiveRecordError => error
      Rails.logger.warn(message: "delivery_telemetry.observation_failed", issue_id: issue.id, error_class: error.class.name)
      nil
    end
  end
end
