# frozen_string_literal: true

module FacetConfidence
  module CloseoutEvaluation
    # Attaches a frozen, retained evaluation report to only the current typed
    # prerequisite occurrences that it assessed. The report is human evidence,
    # not an attestation of whole-issue delivery or policy enforcement.
    # @spec FACET-CONFIDENCE-023
    # @spec PARTIAL-CLOSEOUT-046
    class ReconcileReport
      RELEASED_BY = "facet_confidence_evaluation"
      Result = Data.define(:reconciled, :stale, :notification_ids)

      def self.call(...) = new(...).call

      def initialize(evaluation:)
        @evaluation = evaluation
      end

      def call
        return Result.new(reconciled: 0, stale: 0, notification_ids: []) unless report_ready?

        outcomes = notifications.filter_map { |notification| reconcile(notification) }
        Result.new(reconciled: outcomes.sum { _1.fetch(:reconciled) }, stale: outcomes.sum { _1.fetch(:stale) },
          notification_ids: outcomes.filter_map { _1[:notification_id] })
      end

      private

      attr_reader :evaluation

      def report_ready? = evaluation.frozen? && evaluation.report.present? && evaluation.source_revision.present?

      # The reconciled occurrence can be carried by another owner's
      # notification: when a reassessment moves an occurrence this issue
      # sourced, Reconcile publishes it under the new owner as the subject
      # while preserving this issue in source_issue_number, and the original
      # subject's row is already resolved as misplaced. Rows are therefore
      # located by the occurrence they carry, never by subject alone.
      def notifications
        Notification.active.where(account: evaluation.project.account, source: PartialCloseouts::PREREQUISITE_NOTIFICATION_SOURCE)
          .where("metadata -> 'prerequisites' @> ?::jsonb", [ { "source_issue_number" => evaluation.issue.github_number } ].to_json)
          .order(:id)
      end

      def reconcile(notification)
        notification.with_lock do
          notification.reload
          return unless notification.active?

          occurrences = applicable_occurrences(notification)
          return if occurrences.empty?

          outcomes = occurrences.map { |occurrence| record(notification, occurrence) }
          resolve_if_complete(notification)
          { notification_id: notification.id, reconciled: outcomes.count(:sufficient), stale: outcomes.count(:stale) }
        end
      end

      # Typing is decided per occurrence, not by the notification's top-level
      # workflow marker: merged notifications intentionally retain foreign
      # occurrences (Reconcile#workflow_for writes the marker only when every
      # occurrence is typed), and skipping the whole row for a generic
      # occurrence added later would strand the typed one — a frozen evaluation
      # can never be rerun. Release stays gated on every occurrence in
      # resolve_if_complete.
      def applicable_occurrences(notification)
        PartialCloseouts::PrerequisiteOccurrences.for(notification).select do |occurrence|
          occurrence["kind"] != "external" && occurrence["workflow"] == InboxEscalation::WORKFLOW &&
            occurrence["source_issue_number"].to_i == evaluation.issue.github_number && collection_occurrence?(occurrence)
        end
      end

      # Collection evaluations bind one durable occurrence identity. The
      # notification carrying it may legitimately move during reassessment,
      # but a second child with a separate occurrence for the same parent and
      # revision must remain untouched.
      def collection_occurrence?(occurrence)
        evaluation.collection_issue_id.nil? || occurrence["identity"] == evaluation.collection_prerequisite_identity
      end

      def record(notification, occurrence)
        current = current_for_this_evaluation?(notification, occurrence)
        outcome = current ? "sufficient" : "stale"
        submission = submission_for(occurrence, outcome)
        update_submission(notification, submission)
        outcome.to_sym
      end

      # The evaluation-revision comparison belongs only to the occurrences
      # this evaluation assessed: their recorded revision and their source
      # issue's current revision must both equal the revision it judged.
      def current_for_this_evaluation?(notification, occurrence)
        occurrence["source_revision"] == evaluation.source_revision &&
          PartialCloseouts::PrerequisiteOccurrences.current_source_revision(notification, occurrence) == evaluation.source_revision
      end

      def submission_for(occurrence, outcome)
        { "submission_id" => "facet-confidence-evaluation-#{evaluation.id}-#{occurrence.fetch('identity')}",
          "prerequisite_identity" => occurrence.fetch("identity"), "evidence_type" => "facet_confidence_evaluation",
          "evaluation_id" => evaluation.id, "report_digest" => Digest::SHA256.hexdigest(evaluation.report_markdown.to_s),
          "actor_id" => evaluation.created_by_id, "submitted_at" => evaluation.labels_frozen_at.iso8601,
          "validated_at" => Time.current.iso8601, "source_revision" => occurrence["source_revision"], "outcome" => outcome,
          "reason" => reason_for(outcome) }
      end

      def reason_for(outcome)
        return "The closeout evidence changed after this evaluation; start a new evaluation for the current revision." if outcome == "stale"

        "Frozen facet-confidence evaluation report recorded for this prerequisite occurrence."
      end

      def update_submission(notification, submission)
        submissions = Array(notification.metadata["evidence_submissions"])
        existing = submissions.index { |item| item["submission_id"] == submission["submission_id"] }
        submissions[existing] = submission if existing
        submissions << submission unless existing
        notification.update!(metadata: notification.metadata.merge("evidence_submissions" => submissions))
      end

      def resolve_if_complete(notification)
        occurrences = PartialCloseouts::PrerequisiteOccurrences.for(notification)
        return if occurrences.empty?
        return unless external_occurrences_resolved?(notification)
        return if human_occurrences(occurrences).any? { |occurrence| !sufficient_current_submission?(notification, occurrence) }

        notification.update!(resolved_at: Time.current,
          metadata: notification.metadata.merge("released_by" => RELEASED_BY, "released_at" => Time.current.iso8601))
      end

      # Human evidence cannot stand in for an external dependency transition.
      # Keep this check aligned with ExternalPrerequisites, which is the
      # authority for account-scoped external target state.
      def external_occurrences_resolved?(notification)
        PartialCloseouts::ExternalPrerequisites.states_for(notification).all? do |state|
          state.fetch("state") == "resolved"
        end
      end

      def human_occurrences(occurrences)
        occurrences.reject { |occurrence| occurrence["kind"] == "external" }
      end

      # One notification can merge prerequisites attributed by several runs
      # (PartialCloseouts::Reconcile preserves foreign occurrences), so a
      # sufficient submission recorded by another source issue's evaluation
      # legitimately sits at a revision other than this evaluation's. Each
      # occurrence is therefore validated against its own current source
      # revision, never this evaluation's.
      def sufficient_current_submission?(notification, occurrence)
        submission = Array(notification.metadata["evidence_submissions"]).reverse.find do |item|
          item["prerequisite_identity"] == occurrence["identity"]
        end
        submission&.fetch("outcome", nil) == "sufficient" &&
          submission["source_revision"] == occurrence["source_revision"] && occurrence_revision_current?(notification, occurrence)
      end

      def occurrence_revision_current?(notification, occurrence)
        occurrence["source_revision"].present? &&
          PartialCloseouts::PrerequisiteOccurrences.current_source_revision(notification, occurrence) == occurrence["source_revision"]
      end
    end
  end
end
