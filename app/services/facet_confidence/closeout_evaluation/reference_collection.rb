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
      def self.target_for(project:, issue:) = new(project:, issue:, actor: nil).send(:collection_target)&.issue

      # @spec FACET-CONFIDENCE-024
      def self.source_for(project:, issue:)
        return unless issue&.project_id == project.id

        # Reconciliation releases the typed occurrence's notification after a
        # complete collection. Its durable occurrence identity still owns this
        # child entry, so active-only lookup would reopen an unrelated child
        # evaluation after release.
        escalations = Notification.where(account: project.account,
          source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, subject: issue)
          .includes(:subject).filter_map { |notification| InboxEscalation.for(notification) }
        return issue if escalations.empty?

        sources = escalations.map(&:source_issue)
        return if sources.any?(&:nil?)

        sources = sources.uniq
        sources.sole if sources.one?
      end

      def initialize(project:, issue:, actor:, status: nil)
        @project, @actor = project, actor
        @issue = self.class.source_for(project:, issue:)
        @status = status if @issue == issue
      end

      def call
        return failure("the originating work item must belong to this project") unless issue&.project_id == project.id

        target = collection_target
        return no_target unless target

        result = Start.call(project:, issue:, actor:, status:, collection_binding: target)
        Result.new(success: result.success?, error: result.error, evaluation: result.evaluation,
          resumed: result.resumed, collection_issue: target.issue, outcome: :target_found)
      end

      private

      attr_reader :project, :issue, :actor, :status

      def collection_target
        return unless issue

        child_ids = Issue.where(project:, parent_issue_id: issue.id, is_pull_request: false, github_state: "open").pluck(:id)
        candidates = Notification.active.where(account: project.account,
          source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, subject_type: "Issue", subject_id: child_ids)
          .includes(:subject).flat_map do |notification|
            child = notification.subject
            next [] unless child.is_a?(Issue) && !child.is_pull_request? && child.project_id == project.id &&
              child.parent_issue_id == issue.id && child.github_state == "open"

            typed_collection_occurrences(notification).map do |occurrence|
              Start::CollectionBinding.new(issue: child, prerequisite_identity: occurrence.fetch("identity"))
            end
          end.uniq
        candidates.sole if candidates.one?
      end

      def typed_collection_occurrences(notification)
        PartialCloseouts::PrerequisiteOccurrences.for(notification).select do |occurrence|
          occurrence["kind"] != "external" && occurrence["workflow"] == InboxEscalation::WORKFLOW &&
            occurrence["source_issue_number"].to_i == issue.github_number && occurrence["identity"].present?
        end
      end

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
