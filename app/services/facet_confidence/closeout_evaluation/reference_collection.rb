# frozen_string_literal: true

module FacetConfidence
  module CloseoutEvaluation
    # Starts the one typed, prerequisite-owned collection needed by a parent
    # closeout. Parent admission remains in force except for the explicitly
    # linked collection/measurement cycle.
    # @spec FACET-CONFIDENCE-024
    class ReferenceCollection
      Result = Data.define(:success, :error, :evaluation, :resumed, :collection_issue, :outcome) do
        def success? = success
        def no_target? = outcome == :no_target
      end

      def self.call(...) = new(...).call

      def self.collection_target_for(project:, issue:)
        return unless issue&.project_id == project.id

        child_ids = Issue.where(project:, parent_issue_id: issue.id, is_pull_request: false, github_state: "open").pluck(:id)
        candidates = Notification.active.where(account: project.account,
          source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, subject_type: "Issue", subject_id: child_ids)
          .includes(:subject).flat_map do |notification|
            child = notification.subject
            next [] unless child.is_a?(Issue) && !child.is_pull_request? && child.project_id == project.id &&
              child.parent_issue_id == issue.id && child.github_state == "open"

            typed_collection_occurrences(notification, issue:).map do |occurrence|
              Start::CollectionBinding.new(issue: child, prerequisite_identity: occurrence.fetch("identity"))
            end
          end.uniq
        candidates.sole if candidates.one?
      end

      # @spec FACET-CONFIDENCE-024
      def self.source_for(project:, issue:)
        return unless issue&.project_id == project.id

        # Reconciliation releases the typed occurrence's notification after a
        # complete collection. Its durable occurrence identity still owns this
        # child entry, so active-only lookup would reopen an unrelated child
        # evaluation after release.
        escalations = Notification.where(account: project.account,
          source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, subject: issue)
          .includes(:subject).filter_map do |notification|
            escalation = InboxEscalation.new(notification)
            typed = PartialCloseouts::PrerequisiteOccurrences.for(notification).any? do |occurrence|
              occurrence.is_a?(Hash) && occurrence["workflow"] == InboxEscalation::WORKFLOW
            end
            escalation if escalation.applicable? || typed
          end
        return issue if escalations.empty?

        sources = escalations.map(&:source_issue)
        return if sources.any?(&:nil?)

        sources = sources.uniq
        sources.sole if sources.one?
      end

      def initialize(project:, issue:, actor:)
        @project, @actor = project, actor
        @issue = self.class.source_for(project:, issue:)
      end

      def call
        return failure("the originating work item must belong to this project") unless issue&.project_id == project.id

        target = collection_target
        return no_target unless target

        result = Start.call(project:, issue:, actor:, collection_binding: target)
        Result.new(success: result.success?, error: result.error, evaluation: result.evaluation,
          resumed: result.resumed, collection_issue: target.issue, outcome: :target_found)
      end

      private

      attr_reader :project, :issue, :actor

      def self.typed_collection_occurrences(notification, issue:)
        PartialCloseouts::PrerequisiteOccurrences.for(notification).select do |occurrence|
          occurrence["kind"] != "external" && occurrence["workflow"] == InboxEscalation::WORKFLOW &&
            Integer(occurrence["source_issue_number"].to_s, exception: false) == issue.github_number && occurrence["identity"].present?
        end
      end
      private_class_method :typed_collection_occurrences

      def collection_target = self.class.collection_target_for(project:, issue:)

      def failure(error)
        Result.new(success: false, error:, evaluation: nil, resumed: false, collection_issue: nil, outcome: :failure)
      end

      def no_target
        Result.new(success: false, error: "no typed reference-collection prerequisite is owned by an open native child",
          evaluation: nil, resumed: false, collection_issue: nil, outcome: :no_target)
      end
    end
  end
end
