# frozen_string_literal: true

module FacetConfidence
  module CloseoutEvaluation
    # Starts the one typed, prerequisite-owned collection needed by a parent
    # closeout. Parent admission remains in force except for the explicitly
    # linked collection/measurement cycle.
    # @spec FACET-CONFIDENCE-024
    class ReferenceCollection
      Result = Data.define(:success, :error, :evaluation, :resumed, :collection_issue) do
        def success? = success
      end

      def self.call(...) = new(...).call
      def self.target_for(project:, issue:) = new(project:, issue:, actor: nil).send(:collection_issue)

      def initialize(project:, issue:, actor:, status: nil)
        @project, @issue, @actor, @status = project, issue, actor, status
      end

      def call
        return failure("the originating work item must belong to this project") unless issue.project_id == project.id

        target = collection_issue
        return failure("no typed reference-collection prerequisite is owned by an open native child") unless target

        result = Start.call(project:, issue:, actor:, status: status, collection_issue: target)
        Result.new(success: result.success?, error: result.error, evaluation: result.evaluation,
          resumed: result.resumed, collection_issue: target)
      end

      private

      attr_reader :project, :issue, :actor, :status

      def collection_issue
        candidates = Notification.active.where(account: project.account,
          source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE, subject_type: "Issue")
          .includes(:subject).filter_map do |notification|
            child = notification.subject
            next unless child.is_a?(Issue) && !child.is_pull_request? && child.project_id == project.id &&
              child.parent_issue_id == issue.id && child.github_state == "open"
            next unless typed_collection_occurrence?(notification)

            child
          end.uniq
        candidates.sole if candidates.one?
      end

      def typed_collection_occurrence?(notification)
        PartialCloseouts::PrerequisiteOccurrences.for(notification).any? do |occurrence|
          occurrence["workflow"] == InboxEscalation::WORKFLOW && occurrence["source_issue_number"].to_i == issue.github_number
        end
      end

      def failure(error)
        Result.new(success: false, error:, evaluation: nil, resumed: false, collection_issue: nil)
      end
    end
  end
end
